-- Alchemist's Cookbook 1.1.0 by ClickIT, for WoW Forever (Interface 16001).
--
-- Opening a second profession window closes the first one, and that cancels a
-- repeat craft (smelting x20, potions xN). Alchemist's Cookbook saves each
-- profession's recipe list the moment you open that profession, then lets you
-- browse it in its own window that never touches the real profession window.
-- Your craft keeps running until you jump, move or cancel it.
--
-- It only READS. It never casts, crafts, opens or closes a profession window,
-- and uses no secure templates, so nothing it does can be a protected action.
-- If Auctionator is loaded, the recipe detail also shows To Craft / Profit from
-- its last scanned prices. If it isn't, the window looks exactly as it did before.
-- Item Tree and Korwin Economy are optional too (1.1.0), see "Optional add-ons" below.
--
-- Client API, checked against the Forever 1.60.1 client's own files
-- (Blizzard_APIDocumentationGenerated/TradeSkillUIDocumentation.lua and the
-- Blizzard_Professions UI, read straight from the game data) and against
-- ForeverFishing's MasterChef code: the modern C_TradeSkillUI
-- (GetBaseProfessionInfo, GetChildProfessionInfo, GetRecipeInfo,
-- GetRecipeSchematic, GetRecipeOutputItemData, GetRecipeRequirements,
-- GetRemainingRecasts), C_Item.GetItemCount / GetItemInfo. The classic-era
-- GetTradeSkillInfo / GetCraftInfo globals are kept only as guarded fallbacks
-- (the Forever client ships the modern Professions UI, not the classic one).

local addonName = ... or "AlchemistsCookbook"

local AC = {}
_G.AlchemistsCookbook = AC
AC.VERSION = "1.1.0"
AC.NAME = "Alchemist's Cookbook"

local floor, format, tonumber, tostring, type, select = math.floor, string.format, tonumber, tostring, type, select
local pairs, ipairs, pcall = pairs, ipairs, pcall
local unpack = unpack or table.unpack

local DEFAULTS = {
	minimap = { hide = false, angle = 200 },
	scale = 1,
	pos = nil, -- { point, relPoint, x, y }
	-- Recipe filters (1.0.2), saved per account. They combine with search and each other.
	filters = {
		skillup = false,  -- only recipes that can still give a skill-up (orange / yellow / green)
		have = false,     -- only recipes you can make right now
		haveBank = false, -- "have materials" also counts the bank
	},
	-- Optional add-on integrations (1.1.0), account-wide. They only act when that add-on is loaded.
	integrations = { itemtree = true, korwin = true },
}
local SCALE_MIN, SCALE_MAX, SCALE_STEP = 0.6, 1.5, 0.05

---------------------------------------------------------------------------
-- Chat
---------------------------------------------------------------------------

local PREFIX = "|cffffd100Alchemist's|r |cff40c040Cookbook|r: "
local function out(msg, ...)
	if select("#", ...) > 0 then msg = format(msg, ...) end
	local frame = DEFAULT_CHAT_FRAME
	if frame and frame.AddMessage then frame:AddMessage(PREFIX .. msg) elseif print then print(PREFIX .. msg) end
end
AC.Print = out

---------------------------------------------------------------------------
-- Small safe helpers
---------------------------------------------------------------------------

local function secret(v)
	return v ~= nil and issecretvalue ~= nil and issecretvalue(v) and true or false
end

-- pcall that returns only the first value, or nil on error / secret value.
local function try(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a = pcall(fn, ...)
	if not ok or secret(a) then return nil end
	return a
end

-- pcall returning every value (nil, nil... on error).
local function tryAll(fn, ...)
	if type(fn) ~= "function" then return end
	local r = { pcall(fn, ...) }
	if not r[1] then return end
	return select(2, unpack(r))
end

local function str(v) if type(v) == "string" and v ~= "" and not secret(v) then return v end end
local function num(v) if type(v) == "number" and not secret(v) then return v end end

local function inCombat() return InCombatLockdown and InCombatLockdown() or false end

local function after(sec, fn)
	if C_Timer and C_Timer.After then return C_Timer.After(sec, fn) end
	fn()
end

local function itemIDFromLink(link)
	return type(link) == "string" and tonumber(link:match("item:(%d+)")) or nil
end
AC.ItemIDFromLink = itemIDFromLink

-- name, link, icon (nil while the item isn't cached; asks the game to load it).
local function itemInfo(id)
	if not id then return nil end
	local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
	local name, link, icon
	if getInfo then
		local r = { pcall(getInfo, id) }
		if r[1] then name, link, icon = str(r[2]), str(r[3]), r[11] end
	end
	if not icon then
		local instant = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
		icon = try(instant, id)
	end
	if not name then
		local req = C_Item and C_Item.RequestLoadItemDataByID
		if req then pcall(req, id) end
	end
	return name, link, icon
end
AC.ItemInfo = itemInfo

-- Bags only, and bags + bank (the client remembers the bank after a visit).
function AC.CountItem(id, name)
	local get = (C_Item and C_Item.GetItemCount) or GetItemCount
	local key = id or name
	if not (get and key) then return 0, 0 end
	local bags = num(try(get, key, false)) or 0
	local all = num(try(get, key, true)) or bags
	if all < bags then all = bags end
	return bags, all
end

---------------------------------------------------------------------------
-- Saved data
---------------------------------------------------------------------------

local db, cdb
local function copyDefaults(dst, src)
	for k, v in pairs(src) do
		if type(v) == "table" then
			if type(dst[k]) ~= "table" then dst[k] = {} end
			copyDefaults(dst[k], v)
		elseif dst[k] == nil then
			dst[k] = v
		end
	end
end

function AC.InitDB(saved, savedChar)
	saved = type(saved) == "table" and saved or {}
	copyDefaults(saved, DEFAULTS)
	if type(saved.scale) ~= "number" or saved.scale < SCALE_MIN or saved.scale > SCALE_MAX then saved.scale = 1 end
	savedChar = type(savedChar) == "table" and savedChar or {}
	if type(savedChar.professions) ~= "table" then savedChar.professions = {} end
	if type(savedChar.collapsed) ~= "table" then savedChar.collapsed = {} end
	-- 1.0.2: drop anything saved under a placeholder name or with skill 0/0
	-- (an early scan could save Blacksmithing as "Unknown 0/0").
	local purged = 0
	for pname, p in pairs(savedChar.professions) do
		if AC.IsBadProfessionName(pname) or type(p) ~= "table" or type(p.recipes) ~= "table" or (tonumber(p.maxRank) or 0) <= 0 then
			savedChar.professions[pname] = nil
			savedChar.collapsed[pname] = nil
			purged = purged + 1
		end
	end
	AC.purgedOnLoad = purged
	savedChar.dataVersion = 2
	db, cdb = saved, savedChar
	AC.db, AC.cdb = db, cdb
	return saved, savedChar
end

-- Professions saved on this character, sorted by name.
function AC.ProfessionNames()
	local t = {}
	if cdb then for name in pairs(cdb.professions) do t[#t + 1] = name end end
	table.sort(t)
	return t
end

---------------------------------------------------------------------------
-- Scanning (read-only)
---------------------------------------------------------------------------

-- Modern relative difficulty (Enum.TradeskillRelativeDifficulty) -> classic words.
local DIFF_BY_NUM = { [0] = "optimal", [1] = "medium", [2] = "easy", [3] = "trivial" }
local DIFF_COLOR = {
	optimal = { 1, 0.50, 0.25 }, medium = { 1, 1, 0 }, easy = { 0.25, 0.75, 0.25 },
	trivial = { 0.55, 0.55, 0.55 }, difficult = { 1, 0.1, 0.1 },
}
AC.DIFF_COLOR = DIFF_COLOR

local function diffFromNum(n)
	if type(n) ~= "number" then return "trivial" end
	local E = Enum and Enum.TradeskillRelativeDifficulty
	if E then
		if n == E.Optimal then return "optimal" elseif n == E.Medium then return "medium"
		elseif n == E.Easy then return "easy" elseif n == E.Trivial then return "trivial" end
	end
	return DIFF_BY_NUM[n] or "trivial"
end
AC.DiffFromNum = diffFromNum

local BASIC_REAGENT = (Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic) or 1

-- A name we must never save a profession under: missing, or one of the
-- placeholder strings the client returns while profession data isn't ready.
function AC.IsBadProfessionName(name)
	if type(name) ~= "string" or secret(name) then return true end
	local n = name:gsub("^%s+", ""):gsub("%s+$", "")
	if n == "" or n:upper() == "UNKNOWN" then return true end
	for _, g in ipairs({ "UNKNOWN", "UNKNOWNOBJECT", "UNKNOWN_PROFESSION" }) do
		local v = rawget(_G, g)
		if type(v) == "string" and v ~= "" and n == v then return true end
	end
	return false
end
local badName = AC.IsBadProfessionName

-- Name and rank from a ProfessionInfo table (parent name preferred, so
-- "Classic Blacksmithing" is saved as "Blacksmithing").
local function fromProfessionInfo(info)
	if type(info) ~= "table" then return nil end
	local name = str(info.parentProfessionName)
	if badName(name) then name = str(info.professionName) end
	if badName(name) then name = nil end
	return name, num(info.skillLevel), num(info.maxSkillLevel)
end

-- Profession name / rank for the open window.
local function modernProfession(api)
	local base = try(api.GetBaseProfessionInfo)
	local child = try(api.GetChildProfessionInfo)
	base = type(base) == "table" and base or {}
	child = type(child) == "table" and child or {}
	local name = str(base.professionName) or str(child.parentProfessionName) or str(child.professionName)
	if not name and api.GetTradeSkillDisplayName and num(child.professionID) then
		name = str(try(api.GetTradeSkillDisplayName, child.professionID))
	end
	local rank, maxRank = num(child.skillLevel), num(child.maxSkillLevel)
	if not rank or (rank == 0 and (num(base.skillLevel) or 0) > 0) then
		rank, maxRank = num(base.skillLevel), num(base.maxSkillLevel)
	end
	return name, rank or 0, maxRank or 0, num(base.professionID) or num(child.parentProfessionID), num(child.professionID)
end

local function blockedSource(api)
	for _, m in ipairs({ "IsTradeSkillLinked", "IsTradeSkillGuild", "IsNPCCrafting", "IsRuneforging" }) do
		if api[m] and try(api[m]) then return m end
	end
end

-- Scan the open modern profession window. Returns entry or nil, reason.
function AC.ScanModern()
	local api = C_TradeSkillUI
	if type(api) ~= "table" or not api.GetRecipeInfo then return nil, "noapi" end
	if blockedSource(api) then return nil, "linked" end
	if api.IsDataSourceChanging and try(api.IsDataSourceChanging) then return nil, "busy" end
	local name, rank, maxRank, profID, childID = modernProfession(api)
	if badName(name) then name = nil end

	local ids = try(api.GetAllRecipeIDs)
	if type(ids) ~= "table" or #ids == 0 then ids = try(api.GetFilteredRecipeIDs) end
	if (type(ids) ~= "table" or #ids == 0) and api.GetProfessionSpells and profID then
		ids = try(api.GetProfessionSpells, profID, childID)
	end
	if type(ids) ~= "table" or #ids == 0 then return nil, "empty" end

	-- The client sometimes answers "Unknown" with skill 0/0 while the
	-- profession is still loading. Try the skill line, then the recipes'
	-- own profession, and if it's still unknown, wait and scan again.
	if not name or (maxRank or 0) <= 0 then
		local tries = {}
		if api.GetProfessionInfoBySkillLineID then
			if childID then tries[#tries + 1] = function() return try(api.GetProfessionInfoBySkillLineID, childID) end end
			if profID then tries[#tries + 1] = function() return try(api.GetProfessionInfoBySkillLineID, profID) end end
		end
		if api.GetProfessionInfoByRecipeID then
			for i = 1, math.min(#ids, 5) do
				local rid = ids[i]
				tries[#tries + 1] = function() return try(api.GetProfessionInfoByRecipeID, rid) end
			end
		end
		for _, get in ipairs(tries) do
			local n, r, m = fromProfessionInfo(get())
			if n and not name then name = n end
			if n and n == name and (m or 0) > 0 and (maxRank or 0) <= 0 then rank, maxRank = r or 0, m end
			if name and (maxRank or 0) > 0 then break end
		end
	end
	if not name or (maxRank or 0) <= 0 then return nil, "notready" end

	local catName = {}
	local function category(id)
		if not id then return nil end
		if catName[id] == nil then
			local c = try(api.GetCategoryInfo, id)
			catName[id] = (type(c) == "table" and str(c.name)) or false
		end
		return catName[id] or nil
	end

	local recipes, seen = {}, {}
	for _, id in ipairs(ids) do
		if type(id) == "number" and not seen[id] then
			seen[id] = true
			local info = try(api.GetRecipeInfo, id)
			if type(info) == "table" and info.learned == true and not info.isDummyRecipe
				and not info.isGatheringRecipe and not info.isRecraft and not info.isSalvageRecipe and str(info.name) then
				local r = {
					id = id, name = info.name, icon = info.icon,
					difficulty = diffFromNum(info.relativeDifficulty),
					header = category(info.categoryID) or "Recipes",
					spellLink = str(info.hyperlink) or str(try(api.GetRecipeLink, id)),
					numMin = 1, numMax = 1, reagents = {}, tools = {},
				}
				local sch = try(api.GetRecipeSchematic, id, false)
				if type(sch) == "table" then
					r.numMin = num(sch.quantityMin) or 1
					r.numMax = num(sch.quantityMax) or r.numMin
					r.itemID = num(sch.outputItemID)
					local byID = {}
					for _, slot in ipairs(type(sch.reagentSlotSchematics) == "table" and sch.reagentSlotSchematics or {}) do
						local reagent = type(slot.reagents) == "table" and slot.reagents[1]
						local rid = reagent and num(reagent.itemID)
						local q = num(slot.quantityRequired)
						if slot.required ~= false and (slot.reagentType == nil or slot.reagentType == BASIC_REAGENT)
							and rid and q and q > 0 then
							if byID[rid] then byID[rid].count = byID[rid].count + q
							else
								local rn, rl, ri = itemInfo(rid)
								local e = { id = rid, count = q, name = rn, link = rl, icon = ri }
								r.reagents[#r.reagents + 1] = e
								byID[rid] = e
							end
						end
					end
				end
				local outp = try(api.GetRecipeOutputItemData, id)
				if type(outp) == "table" then
					r.itemID = r.itemID or num(outp.itemID)
					r.link = str(outp.hyperlink)
					r.icon = r.icon or outp.icon
				end
				if r.itemID and not r.link then local _, l = itemInfo(r.itemID) r.link = l end
				local reqs = try(api.GetRecipeRequirements, id)
				if type(reqs) == "table" then
					for _, q in ipairs(reqs) do
						if type(q) == "table" and str(q.name) then r.tools[#r.tools + 1] = q.name end
					end
				end
				recipes[#recipes + 1] = r
			end
		end
	end
	if #recipes == 0 then return nil, "empty" end
	return { name = name, rank = rank, maxRank = maxRank, professionID = profID, recipes = recipes, api = "modern" }
end

-- Classic-era trade skill window (GetTradeSkillInfo...). Fallback only.
function AC.ScanClassicTrade()
	if not (GetNumTradeSkills and GetTradeSkillInfo) then return nil, "noapi" end
	local name, rank, maxRank = tryAll(GetTradeSkillLine)
	name = str(name)
	if badName(name) then return nil, "notready" end
	if (num(maxRank) or 0) <= 0 then return nil, "notready" end
	local n = num(try(GetNumTradeSkills)) or 0
	local recipes, header, collapsed = {}, "Recipes", false
	for i = 1, n do
		local rname, kind = tryAll(GetTradeSkillInfo, i)
		rname = str(rname)
		if rname then
			if kind == "header" or kind == "subheader" then
				header = rname
				local _, _, _, expanded = tryAll(GetTradeSkillInfo, i)
				if expanded == false then collapsed = true end
			else
				local r = { id = nil, name = rname, difficulty = DIFF_COLOR[kind] and kind or "trivial", header = header,
					icon = try(GetTradeSkillIcon, i), link = str(try(GetTradeSkillItemLink, i)),
					spellLink = str(try(GetTradeSkillRecipeLink, i)), reagents = {}, tools = {} }
				r.itemID = itemIDFromLink(r.link)
				local lo, hi = tryAll(GetTradeSkillNumMade, i)
				r.numMin, r.numMax = num(lo) or 1, num(hi) or num(lo) or 1
				for j = 1, num(try(GetTradeSkillNumReagents, i)) or 0 do
					local rn, ri, need = tryAll(GetTradeSkillReagentInfo, i, j)
					local rl = str(try(GetTradeSkillReagentItemLink, i, j))
					if str(rn) or rl then
						r.reagents[#r.reagents + 1] = { id = itemIDFromLink(rl), name = str(rn), link = rl, icon = ri, count = num(need) or 1 }
					end
				end
				local tools = { tryAll(GetTradeSkillTools, i) }
				for k = 1, #tools, 2 do if str(tools[k]) then r.tools[#r.tools + 1] = tools[k] end end
				recipes[#recipes + 1] = r
			end
		end
	end
	if #recipes == 0 then return nil, "empty" end
	return { name = name, rank = num(rank) or 0, maxRank = num(maxRank) or 0, recipes = recipes, api = "classic", partial = collapsed }
end

-- Classic Craft window (Enchanting / Beast Training). Fallback only.
function AC.ScanClassicCraft()
	if not (GetNumCrafts and GetCraftInfo) then return nil, "noapi" end
	local name, rank, maxRank = tryAll(GetCraftDisplaySkillLine)
	name = str(name) or str(try(GetCraftName))
	if badName(name) then return nil, "notready" end
	local recipes, header = {}, "Recipes"
	for i = 1, num(try(GetNumCrafts)) or 0 do
		local rname, _, kind = tryAll(GetCraftInfo, i)
		rname = str(rname)
		if rname then
			if kind == "header" then header = rname
			else
				local r = { name = rname, difficulty = DIFF_COLOR[kind] and kind or "trivial", header = header,
					icon = try(GetCraftIcon, i), link = str(try(GetCraftItemLink, i)), reagents = {}, tools = {},
					numMin = 1, numMax = 1 }
				r.itemID = itemIDFromLink(r.link)
				if GetCraftNumMade then local lo, hi = tryAll(GetCraftNumMade, i) r.numMin, r.numMax = num(lo) or 1, num(hi) or num(lo) or 1 end
				for j = 1, num(try(GetCraftNumReagents, i)) or 0 do
					local rn, ri, need = tryAll(GetCraftReagentInfo, i, j)
					local rl = str(try(GetCraftReagentItemLink, i, j))
					if str(rn) or rl then
						r.reagents[#r.reagents + 1] = { id = itemIDFromLink(rl), name = str(rn), link = rl, icon = ri, count = num(need) or 1 }
					end
				end
				local focus = str(try(GetCraftSpellFocus, i))
				if focus then r.tools[1] = focus end
				recipes[#recipes + 1] = r
			end
		end
	end
	if #recipes == 0 then return nil, "empty" end
	return { name = name, rank = num(rank) or 0, maxRank = num(maxRank) or 0, recipes = recipes, api = "craft" }
end

-- Store a scan. An empty or failed scan never replaces good saved data.
function AC.Store(entry)
	if not (cdb and type(entry) == "table" and type(entry.recipes) == "table" and #entry.recipes > 0) then return false end
	if badName(entry.name) or (num(entry.maxRank) or 0) <= 0 then return false end -- never save as "Unknown" / 0-0
	entry.api = nil
	entry.scannedAt = (time and time()) or 0
	local old = cdb.professions[entry.name]
	cdb.professions[entry.name] = entry
	if AC.OnStored then AC.OnStored(entry.name, not old) end
	return true
end

-- kind: "trade" (modern first, classic fallback) or "craft".
function AC.ScanAndStore(kind)
	local entry, why
	if kind == "craft" then
		entry, why = AC.ScanClassicCraft()
	else
		entry, why = AC.ScanModern()
		if not entry and why == "noapi" then entry, why = AC.ScanClassicTrade() end
	end
	if entry and AC.Store(entry) then return entry end
	return nil, why
end

-- Debounced scans after profession events.
local pending, lastScan = {}, {}
local RETRIES = 4
function AC.RequestScan(kind, force)
	kind = kind or "trade"
	local now = GetTime and GetTime() or 0
	if not force and lastScan[kind] and now - lastScan[kind] < 5 then return end
	if pending[kind] then return end
	pending[kind] = true
	local tries = 0
	local function run()
		local entry, why = AC.ScanAndStore(kind)
		tries = tries + 1
		if not entry and (why == "busy" or why == "empty" or why == "notready") and tries < RETRIES then
			after(1, run)
			return
		end
		pending[kind] = nil
		lastScan[kind] = GetTime and GetTime() or 0
	end
	after(0.5, run)
end

---------------------------------------------------------------------------
-- Core logic used by the window (testable)
---------------------------------------------------------------------------

-- How many times the recipe can be made from your bags (and bags + bank).
function AC.Craftable(recipe)
	if type(recipe) ~= "table" or type(recipe.reagents) ~= "table" or #recipe.reagents == 0 then return 0, 0, false end
	local bagsMin, allMin
	for _, rg in ipairs(recipe.reagents) do
		local need = rg.count or 1
		if need < 1 then need = 1 end
		local bags, all = AC.CountItem(rg.id, rg.name)
		local b, a = floor(bags / need), floor(all / need)
		bagsMin = bagsMin and math.min(bagsMin, b) or b
		allMin = allMin and math.min(allMin, a) or a
	end
	return bagsMin or 0, allMin or 0, true
end

-- Optional Auctionator prices (1.0.5). Detected at use time; no settings.
-- Vendor buy price if present, otherwise AH; AH if vendor is more than 5x AH.
-- Profit is the product's AH price * numMin * 0.95 (AH cut) minus craft cost.
local AH_CUT = 0.95

function AC.AuctionatorAPI()
	local A = _G.Auctionator
	local v1 = type(A) == "table" and A.API and A.API.v1
	if type(v1) ~= "table" or type(v1.GetAuctionPriceByItemID) ~= "function" then return nil end
	return v1
end

local function moneyText(copper)
	copper = floor((num(copper) or 0) + 0.5)
	if copper < 0 then copper = 0 end
	local s = try(GetMoneyString, copper, true)
	if s then return s end
	local g = floor(copper / 10000)
	local si = floor((copper % 10000) / 100)
	local c = copper % 100
	if g > 0 then
		if si > 0 and c > 0 then return format("%dg %ds %dc", g, si, c) end
		if si > 0 then return format("%dg %ds", g, si) end
		if c > 0 then return format("%dg %dc", g, c) end
		return format("%dg", g)
	end
	if si > 0 then
		if c > 0 then return format("%ds %dc", si, c) end
		return format("%ds", si)
	end
	return format("%dc", c)
end
AC.MoneyText = moneyText

-- Unit price in copper, or nil if neither vendor nor AH has one.
function AC.ItemUnitPrice(api, itemID)
	itemID = num(itemID)
	if type(api) ~= "table" or not itemID then return nil end
	local vendor, auction
	if type(api.GetVendorPriceByItemID) == "function" then
		vendor = num(try(api.GetVendorPriceByItemID, AC.NAME, itemID))
	end
	if type(api.GetAuctionPriceByItemID) == "function" then
		auction = num(try(api.GetAuctionPriceByItemID, AC.NAME, itemID))
	end
	if vendor and auction and vendor > 5 * auction then return auction end
	return vendor or auction
end

-- Returns cost, incomplete, ready. ready is false when Auctionator isn't loaded.
function AC.CraftCost(recipe)
	local api = AC.AuctionatorAPI()
	if not api then return nil, false, false end
	if type(recipe) ~= "table" or type(recipe.reagents) ~= "table" then return 0, false, true end
	local total, incomplete = 0, false
	for i = 1, #recipe.reagents do
		local rg = recipe.reagents[i]
		local count = (rg and num(rg.count)) or 1
		if count < 1 then count = 1 end
		local unit = AC.ItemUnitPrice(api, rg and rg.id)
		if unit then
			total = total + unit * count
		else
			incomplete = true
		end
	end
	return total, incomplete, true
end

-- Product AH * numMin * 0.95 minus cost. Nil when there's no output or no product price.
function AC.CraftProfit(recipe, cost)
	local api = AC.AuctionatorAPI()
	if not api or type(recipe) ~= "table" then return nil end
	local itemID = num(recipe.itemID)
	local link = str(recipe.link)
	if not itemID and not link then return nil end
	local price
	if link and type(api.GetAuctionPriceByItemLink) == "function" then
		price = num(try(api.GetAuctionPriceByItemLink, AC.NAME, link))
	end
	if price == nil and itemID then
		price = num(try(api.GetAuctionPriceByItemID, AC.NAME, itemID))
	end
	if price == nil then return nil end
	return price * (num(recipe.numMin) or 1) * AH_CUT - (num(cost) or 0)
end

-- "To Craft: ..." and optional "Profit: ..." lines, or nil if Auctionator isn't loaded.
function AC.CraftPriceText(recipe)
	local cost, incomplete, ready = AC.CraftCost(recipe)
	if not ready then return nil end
	local text = "To Craft: " .. moneyText(cost or 0)
	if incomplete then text = text .. " (incomplete)" end
	local profit = AC.CraftProfit(recipe, cost)
	if profit ~= nil then
		local ptext
		if profit < 0 then ptext = "|cffff4040-" .. moneyText(-profit) .. "|r"
		else ptext = moneyText(profit) end
		text = text .. "\nProfit: " .. ptext
	end
	return text
end


-- Add Auctionator's Vendor / Auction lines to a Cookbook tooltip.
-- Auctionator only hooks GameTooltip (and a short name whitelist), so our
-- own tooltip never gets those lines on its own. We call its ShowTipWithPricing
-- so the formatting matches bags. If that function is missing, we add the
-- same labels from API.v1 and the item's vendor sell price.
function AC.TooltipHasAuctionatorPrices(tip)
	if type(tip) ~= "table" and type(tip) ~= "userdata" then return false end
	local vendor, auction = "Vendor", "Auction"
	local A = _G.Auctionator
	if A and A.Locales and type(A.Locales.Apply) == "function" then
		vendor = try(A.Locales.Apply, "VENDOR") or vendor
		auction = try(A.Locales.Apply, "AUCTION") or auction
	end
	local function isPrice(text)
		if type(text) ~= "string" then return false end
		return text == vendor or text:sub(1, #vendor) == vendor or text == auction or text:sub(1, #auction) == auction
	end
	if type(tip.priceLines) == "table" then
		for i = 1, #tip.priceLines do
			if isPrice(tip.priceLines[i]) then return true end
		end
	end
	local name = try(tip.GetName, tip)
	local numLines = try(tip.NumLines, tip)
	if type(name) == "string" and type(numLines) == "number" then
		for i = 1, numLines do
			local fs = _G[name .. "TextLeft" .. i]
			local text = fs and try(fs.GetText, fs)
			if isPrice(text) then return true end
		end
	end
	return false
end

local function itemLinkForTip(link, itemID)
	if type(link) == "string" and link:find("item:", 1, true) and not link:find("|Hspell:", 1, true) then
		return link:match("|H(item:[^|]+)") or link
	end
	itemID = num(itemID)
	if not itemID then return nil end
	local _, l = itemInfo(itemID)
	return l or ("item:" .. itemID)
end

local function fallbackTipPrices(tip, api, link, itemID, count)
	if type(tip.AddDoubleLine) ~= "function" then return end
	local vendor = num((function()
		local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
		if type(getInfo) ~= "function" then return end
		local r = { pcall(getInfo, itemID or link) }
		if r[1] then return r[12] end
	end)())
	local auction
	if link and type(api.GetAuctionPriceByItemLink) == "function" then
		auction = num(try(api.GetAuctionPriceByItemLink, AC.NAME, link))
	end
	if auction == nil and itemID and type(api.GetAuctionPriceByItemID) == "function" then
		auction = num(try(api.GetAuctionPriceByItemID, AC.NAME, itemID))
	end
	local function amount(unit)
		if not unit or unit <= 0 then return nil end
		if count > 1 then return moneyText(unit) .. " / " .. moneyText(unit * count) end
		return moneyText(unit)
	end
	if vendor and vendor > 0 then pcall(tip.AddDoubleLine, tip, "Vendor", amount(vendor)) end
	if auction and auction > 0 then pcall(tip.AddDoubleLine, tip, "Auction", amount(auction)) end
end

function AC.AddAuctionatorTip(tip, link, itemID, count)
	if not tip then return false end
	local itemLink = itemLinkForTip(link, itemID)
	if not itemLink then return false end
	count = num(count) or 1
	if count < 1 then count = 1 end
	if AC.TooltipHasAuctionatorPrices(tip) then return false end
	local A = _G.Auctionator
	local show = A and A.Tooltip and A.Tooltip.ShowTipWithPricing
	if type(show) == "function" then
		if pcall(show, tip, itemLink, count) then
			after(0, function() if tip.IsShown and tip:IsShown() and tip.Show then tip:Show() end end)
			return true
		end
	end
	local api = AC.AuctionatorAPI()
	if not api then return false end
	if AC.TooltipHasAuctionatorPrices(tip) then return false end
	fallbackTipPrices(tip, api, itemLink, num(itemID) or itemIDFromLink(itemLink), count)
	return AC.TooltipHasAuctionatorPrices(tip)
end

---------------------------------------------------------------------------
-- Optional add-ons (1.1.0): Item Tree and Korwin Economy.
-- Both are found at use time, never required, and each has its own switch
-- (account-wide, on by default). Nothing here runs unless the add-on is loaded
-- AND its switch is on, so without them the Cookbook is exactly as before.
--   Item Tree     the tree button, Ctrl+right-click (or whatever click you chose
--                 in Item Tree) on a Cookbook item, and Item Tree's own "tree for
--                 the hovered item" key on a Cookbook tooltip. Item Tree's block
--                 on the tooltip itself needs nothing from us.
--   Korwin Economy  its cost / profit lines under the reagents (the vendor prices it
--                 has learned fill in what Auctionator has no price for), the buy-below
--                 price in reagent tooltips, and its disenchant value.
-- Only Item Tree's slash command, the game's own HandleModifiedItemClick and
-- the global table Korwin Economy publishes are used; every call is guarded.
---------------------------------------------------------------------------
local INTEGRATIONS = { itemtree = "ItemTree", korwin = "KorwinEconomy" }
AC.INTEGRATION_NAMES = { itemtree = "Item Tree", korwin = "Korwin Economy" }

local function addonLoaded(name)
	local isLoaded = (C_AddOns and C_AddOns.IsAddOnLoaded) or IsAddOnLoaded
	if type(isLoaded) ~= "function" then return false end
	local ok, loaded = pcall(isLoaded, name)
	return ok and loaded and true or false
end

-- Item Tree's slash handler is how another add-on opens its window ("/itemtree show <item id>").
function AC.ItemTreeReady()
	return addonLoaded(INTEGRATIONS.itemtree) and type(SlashCmdList) == "table" and type(SlashCmdList.ITEMTREE) == "function"
end

-- Korwin Economy's published table, when it is loaded and has the parts used below.
function AC.KorwinAPI()
	if not addonLoaded(INTEGRATIONS.korwin) then return nil end
	local K = _G.KorwinEconomy
	if type(K) ~= "table" or type(K.Prices) ~= "table" then return nil end
	if type(K.Prices.Auction) ~= "function" or type(K.Prices.Vendor) ~= "function" then return nil end
	return K
end

function AC.IntegrationInstalled(key)
	if key == "itemtree" then return AC.ItemTreeReady() end
	if key == "korwin" then return AC.KorwinAPI() ~= nil end
	return false
end

function AC.IntegrationOn(key)
	if not (db and db.integrations and db.integrations[key] ~= false) then return false end
	return AC.IntegrationInstalled(key)
end

-- key: "itemtree" or "korwin"; value nil toggles. Returns the new value.
function AC.SetIntegration(key, value)
	if not (db and INTEGRATIONS[key]) then return nil end
	if value == nil then value = db.integrations[key] == false end
	db.integrations[key] = value and true or false
	if not value and key == "itemtree" and AC.NoteHover then AC.NoteHover(nil) end
	if AC.Refresh then AC.Refresh() end
	if AC.RefreshPanel then AC.RefreshPanel() end
	return db.integrations[key]
end

-- Item Tree -----------------------------------------------------------------

function AC.OpenItemTree(itemID)
	itemID = num(itemID)
	if not (itemID and itemID > 0) or not AC.IntegrationOn("itemtree") then return false end
	return (pcall(SlashCmdList.ITEMTREE, "show " .. floor(itemID)))
end

local function modifierHeld()
	return (IsShiftKeyDown and IsShiftKeyDown()) or (IsControlKeyDown and IsControlKeyDown()) or (IsAltKeyDown and IsAltKeyDown()) or false
end

-- A click on an item in the Cookbook with Shift, Ctrl or Alt held goes through the game's
-- own modified-click function, the one bag slots use: Shift links the item into an open chat
-- box, Ctrl tries it on, and Item Tree (which listens there) opens its tree on the click you
-- picked in its settings, Ctrl + right-click by default. Returns true when the game used the click.
function AC.ModifiedItemClick(link, itemID)
	if not modifierHeld() or not AC.IntegrationOn("itemtree") then return false end
	local handle = _G.HandleModifiedItemClick
	if type(handle) ~= "function" then return false end
	itemID = num(itemID) or itemIDFromLink(link)
	if not (str(link) and link:find("|Hitem:", 1, true)) then
		link = itemID and ("item:" .. floor(itemID)) or nil
	end
	if not link then return false end
	local ok, used = pcall(handle, link)
	return ok and used == true
end

-- Item Tree's "tree for the hovered item" key only looks at the game's own tooltips, and the
-- Cookbook shows items in its own. While a Cookbook item tooltip is up, a small invisible
-- frame listens for that same key (whatever you bound it to) and opens the tree for it.
-- Every other key is passed straight on to the game.
local MODIFIER_KEYS = { LALT = true, RALT = true, LCTRL = true, RCTRL = true, LSHIFT = true, RSHIFT = true, LMETA = true, RMETA = true }
local hoverItem, keyFrame

local function keyChord(key)
	return (IsAltKeyDown and IsAltKeyDown() and "ALT-" or "") .. (IsControlKeyDown and IsControlKeyDown() and "CTRL-" or "")
		.. (IsShiftKeyDown and IsShiftKeyDown() and "SHIFT-" or "") .. (IsMetaKeyDown and IsMetaKeyDown() and "META-" or "") .. key
end

local function onKeyDown(self, key)
	self:SetPropagateKeyboardInput(true)
	if not hoverItem or MODIFIER_KEYS[key] or type(GetBindingKey) ~= "function" then return end
	local first, second = GetBindingKey("ITEMTREE_OPEN")
	if not (first or second) then return end
	local chord = keyChord(key)
	if (chord == first or chord == second) and AC.OpenItemTree(hoverItem) then
		self:SetPropagateKeyboardInput(false)
	end
end

-- The item under the cursor in a Cookbook tooltip, or nil when the tooltip goes away.
function AC.NoteHover(itemID)
	itemID = num(itemID)
	hoverItem = itemID
	if not itemID then
		if keyFrame then keyFrame:EnableKeyboard(false) end
		return
	end
	if not (CreateFrame and AC.IntegrationOn("itemtree")) then return end
	if not keyFrame then
		keyFrame = CreateFrame("Frame")
		keyFrame:SetScript("OnKeyDown", onKeyDown)
	end
	keyFrame:EnableKeyboard(true)
end
AC._keyFrame = function() return keyFrame end -- tests

-- Korwin Economy -------------------------------------------------------------

local KORWIN_GREEN, KORWIN_RED, KORWIN_GREY = "|cff1eff10", "|cffff4040", "|cffa6a6a6"

local function signedMoney(copper)
	copper = copper or 0
	if copper < 0 then return KORWIN_RED .. "-" .. moneyText(-copper) .. "|r" end
	if copper == 0 then return moneyText(0) end
	return KORWIN_GREEN .. "+" .. moneyText(copper) .. "|r"
end

local function sellPriceOf(itemID)
	local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
	if type(getInfo) ~= "function" then return nil, true end
	local r = { pcall(getInfo, itemID) }
	if not (r[1] and r[2]) then return nil, true end -- not cached yet; GET_ITEM_INFO_RECEIVED refreshes the window
	return num(r[12]) or 0, false
end

-- What one craft of a saved recipe costs and earns, by Korwin Economy's rules (the same as its
-- profession-window block): each reagent at the cheaper of its auction and vendor price (the
-- vendor's wins a tie), the product sold to a vendor, or at auction with the 5% cut taken off.
-- Returns nil when Korwin Economy isn't there. Fields: cost (nil when a reagent has no price),
-- complete, missing (first unpriced reagent), reagents[i] = { id, name, count, price, source,
-- estimated, buyBelow }, qty, vendorProfit, ahProfit, disenchant, pending.
function AC.KorwinCraft(recipe)
	local K = AC.KorwinAPI()
	if not K or type(recipe) ~= "table" or type(recipe.reagents) ~= "table" then return nil end
	local cut = num(K.AH_CUT) or 0.05
	local res = { reagents = {}, complete = true, qty = num(recipe.numMin) or 1, pending = false }
	local total = 0
	for _, rg in ipairs(recipe.reagents) do
		local id = num(rg.id)
		local count = num(rg.count) or 1
		if count < 1 then count = 1 end
		local entry = { id = id, count = count, name = str(rg.name) or (id and (itemInfo(id))) or (id and ("item " .. id)) or "?" }
		if id then
			local vendor, vsource = tryAll(K.Prices.Vendor, id)
			vendor, vsource = num(vendor), str(vsource)
			local auction = num(try(K.Prices.Auction, id))
			if auction and vendor then
				if auction < vendor then entry.price, entry.source = auction, "auction"
				else entry.price, entry.source = vendor, vsource or "vendor" end
			elseif auction then entry.price, entry.source = auction, "auction"
			elseif vendor then entry.price, entry.source = vendor, vsource or "vendor" end
			entry.estimated = entry.source == "estimate"
		end
		if entry.price then
			total = total + entry.price * count
		else
			res.complete = false
			res.missing = res.missing or entry
		end
		res.reagents[#res.reagents + 1] = entry
	end
	if res.complete then res.cost = total end
	local itemID = num(recipe.itemID)
	local vendorRevenue, ahRevenue
	if itemID then
		local sell, loading = sellPriceOf(itemID)
		res.pending = loading
		if sell and sell > 0 then vendorRevenue = sell * res.qty end
		local auction = num(try(K.Prices.Auction, itemID))
		if auction then ahRevenue = auction * res.qty * (1 - cut) end
		local D = K.Disenchant
		if type(D) == "table" and type(D.Value) == "function" then
			local ok, value, waiting = pcall(D.Value, itemID)
			if ok and type(value) == "table" then res.disenchant = value end
			if ok and waiting then res.pending = true end
		end
	end
	res.vendorRevenue, res.ahRevenue = vendorRevenue, ahRevenue
	if res.cost then
		if vendorRevenue then res.vendorProfit = vendorRevenue - res.cost end
		if ahRevenue then res.ahProfit = ahRevenue - res.cost end
		-- the most that can be paid for an auction-bought reagent before a vendor sale makes nothing,
		-- the other reagents held at their price (Korwin Economy's "buy below")
		for _, entry in ipairs(res.reagents) do
			if entry.source == "auction" and vendorRevenue then
				entry.buyBelow = (vendorRevenue - (res.cost - entry.price * entry.count)) / entry.count
			end
		end
	end
	return res
end

local function koMoney(K, copper)
	local fmt = type(K.Money) == "table" and K.Money.Format
	local text = fmt and try(fmt, copper)
	return text or moneyText(copper)
end

-- The summary lines under the reagents: { text, rank } with rank 1 the most important.
-- "room" is how many fit; the full breakdown is in the block's tooltip.
function AC.KorwinLines(recipe, room)
	local res = AC.KorwinCraft(recipe)
	if not res then return nil end
	local K = AC.KorwinAPI()
	local lines = {}
	local head = "|cff33ccffKorwin Economy|r  "
	if res.cost then head = head .. "cost " .. moneyText(res.cost)
	elseif res.missing then head = head .. KORWIN_GREY .. "no price for " .. res.missing.name .. "|r" end
	lines[#lines + 1] = { head, 1 }
	local vendor
	if res.pending then vendor = KORWIN_GREY .. "..." .. "|r"
	elseif not res.vendorRevenue then vendor = KORWIN_GREY .. "vendors do not buy this" .. "|r"
	elseif res.vendorProfit then vendor = signedMoney(res.vendorProfit)
	else vendor = KORWIN_GREY .. "needs every reagent priced" .. "|r" end
	lines[#lines + 1] = { "Profit if sold to vendor: " .. vendor, 2 }
	if res.ahProfit then lines[#lines + 1] = { "Profit if sold at auction: " .. signedMoney(res.ahProfit), 3 } end
	local limits = {}
	for _, entry in ipairs(res.reagents) do
		if entry.buyBelow then
			if #limits == 2 then limits[#limits + 1] = "..." break end
			limits[#limits + 1] = entry.buyBelow < 0 and (entry.name .. " never") or (entry.name .. " " .. moneyText(entry.buyBelow))
		end
	end
	if #limits > 0 then lines[#lines + 1] = { "Buy below: " .. table.concat(limits, ", "), 4 } end
	if res.disenchant and type(K.Disenchant.Text) == "function" then
		local text = try(K.Disenchant.Text, res.disenchant, res.qty)
		if text then lines[#lines + 1] = { KORWIN_GREY .. "Disenchant: " .. text .. "|r", 5 } end
	end
	room = num(room) or #lines
	local texts = {}
	for _, line in ipairs(lines) do if line[2] <= room then texts[#texts + 1] = line[1] end end
	return texts, res
end

-- The full breakdown for the Korwin block, in the game tooltip (the same shape as Korwin Economy's own).
function AC.ShowKorwinTooltip(anchor, recipe)
	local res = AC.KorwinCraft(recipe)
	local K = AC.KorwinAPI()
	if not (res and K and GameTooltip) then return false end
	GameTooltip:SetOwner(anchor, "ANCHOR_RIGHT")
	GameTooltip:ClearLines()
	GameTooltip:AddLine(str(recipe.link) or str(recipe.name) or "Recipe", 1, 1, 1)
	GameTooltip:AddLine("Reagents, at the cheaper of auction and vendor", 1, 0.82, 0)
	for _, e in ipairs(res.reagents) do
		local note = e.source == "auction" and "auction" or (e.estimated and "vendor, estimated" or (e.source and "vendor"))
		GameTooltip:AddDoubleLine(format("%s x%d", e.name, e.count), e.price and (koMoney(K, e.price) .. (note and (" (" .. note .. ")") or "")) or "no price", 1, 1, 1, 1, 1, 1)
		if e.buyBelow then
			GameTooltip:AddLine("    buy below " .. (e.buyBelow < 0 and "never" or koMoney(K, e.buyBelow)), 0.65, 0.65, 0.65)
		end
	end
	GameTooltip:AddLine(" ")
	GameTooltip:AddDoubleLine("Cost to craft", res.cost and koMoney(K, res.cost) or "incomplete", 1, 1, 1, 1, 1, 1)
	if res.vendorRevenue then
		GameTooltip:AddDoubleLine("Sold to a vendor", koMoney(K, res.vendorRevenue), 1, 1, 1, 1, 1, 1)
		if res.vendorProfit then GameTooltip:AddDoubleLine("Profit if sold to vendor", signedMoney(res.vendorProfit), 1, 1, 1, 1, 1, 1) end
	end
	if res.ahRevenue then
		GameTooltip:AddDoubleLine("Sold at auction, after the cut", koMoney(K, res.ahRevenue), 1, 1, 1, 1, 1, 1)
		if res.ahProfit then GameTooltip:AddDoubleLine("Profit if sold at auction", signedMoney(res.ahProfit), 1, 1, 1, 1, 1, 1) end
	end
	if res.disenchant and type(K.Disenchant.AddToTooltip) == "function" then
		pcall(K.Disenchant.AddToTooltip, GameTooltip, res.disenchant, res.qty)
	end
	GameTooltip:AddLine(" ")
	GameTooltip:AddLine("Prices come from Korwin Economy. A buy-below price holds while the other reagents keep theirs.", 0.65, 0.65, 0.65, true)
	GameTooltip:Show()
	return true
end

-- Extra lines for a Cookbook item tooltip. A reagent gets Korwin Economy's buy-below price for the open
-- recipe; the recipe's product gets its disenchant breakdown, but only if you turned
-- "Disenchant value on item tooltips" on in Korwin Economy itself (its own tooltips obey that too).
function AC.KorwinTooltipExtra(tip, recipe, itemID, isReagent)
	local K = AC.IntegrationOn("korwin") and AC.KorwinAPI()
	itemID = num(itemID)
	if not (K and tip and itemID and type(recipe) == "table") then return end
	if isReagent then
		local res = AC.KorwinCraft(recipe)
		for _, e in ipairs(res and res.reagents or {}) do
			if e.id == itemID and e.price then
				tip:AddLine(" ")
				tip:AddDoubleLine("Korwin Economy", koMoney(K, e.price) .. (e.source == "auction" and " (auction)" or (e.estimated and " (vendor, estimated)" or " (vendor)")), 0.2, 0.8, 1, 1, 1, 1)
				if e.buyBelow then
					tip:AddLine("Buy below " .. (e.buyBelow < 0 and "never" or koMoney(K, e.buyBelow)) .. " to still profit if sold to a vendor", 0.65, 0.65, 0.65)
				end
				return
			end
		end
	elseif itemID == num(recipe.itemID) and type(K.db) == "table" and type(K.db.opts) == "table" and K.db.opts.deTooltip == true then
		local D = K.Disenchant
		if type(D) == "table" and type(D.Value) == "function" and type(D.AddToTooltip) == "function" then
			local ok, value = pcall(D.Value, itemID)
			if ok and type(value) == "table" then pcall(D.AddToTooltip, tip, value, num(recipe.numMin) or 1) end
		end
	end
end

local function lower(s) return type(s) == "string" and s:lower() or "" end

function AC.Matches(recipe, query)
	query = lower(query):gsub("^%s+", ""):gsub("%s+$", "")
	if query == "" then return true end
	if lower(recipe.name):find(query, 1, true) then return true end
	for _, rg in ipairs(recipe.reagents or {}) do
		local n = rg.name or (rg.id and itemInfo(rg.id))
		if n then rg.name = n end
		if lower(n):find(query, 1, true) then return true end
	end
	return false
end

-- Recipe filters ----------------------------------------------------------

local SKILLUP = { optimal = true, medium = true, easy = true }
AC.FILTERS = { skillup = "Skill-ups only", have = "Have materials", haveBank = "Count bank for \"Have materials\"" }

function AC.CanSkillUp(recipe)
	return SKILLUP[recipe and recipe.difficulty or ""] == true
end

-- Makeable now: from bags, or bags + bank with withBank. Recipes with no
-- reagents always count.
function AC.HaveMaterials(recipe, withBank)
	local bags, all, has = AC.Craftable(recipe)
	if not has then return true end
	return (withBank and all or bags) >= 1
end

function AC.Filters()
	local f = db and db.filters or {}
	return f.skillup == true, f.have == true, f.haveBank == true
end

function AC.FiltersActive()
	local su, hv = AC.Filters()
	return su or hv
end

function AC.PassesFilters(recipe)
	local su, hv, bank = AC.Filters()
	if su and not AC.CanSkillUp(recipe) then return false end
	if hv and not AC.HaveMaterials(recipe, bank) then return false end
	return true
end

-- Names of the filters that are on, for messages.
function AC.ActiveFilterNames()
	local su, hv, bank = AC.Filters()
	local t = {}
	if su then t[#t + 1] = AC.FILTERS.skillup end
	if hv then t[#t + 1] = AC.FILTERS.have .. (bank and " (bags + bank)" or "") end
	return t
end

-- key: "skillup", "have" or "haveBank"; value nil toggles. Returns the new value.
function AC.SetFilter(key, value)
	if not (db and AC.FILTERS[key]) then return nil end
	if value == nil then value = not db.filters[key] end
	db.filters[key] = value and true or false
	if AC.Refresh then AC.Refresh() end
	if AC.RefreshPanel then AC.RefreshPanel() end
	return db.filters[key]
end

-- Visible rows for a profession: headers (in first-seen order) and recipes.
-- Collapsed headers hide their recipes unless a search is active. While a
-- search or a filter is active, headers with nothing left under them are hidden.
function AC.BuildRows(profName, query)
	local rows = {}
	local p = cdb and cdb.professions[profName]
	if not p then return rows end
	local collapsed = cdb.collapsed[profName] or {}
	local order, groups = {}, {}
	for _, r in ipairs(p.recipes) do
		local h = r.header or "Recipes"
		if not groups[h] then groups[h] = {} order[#order + 1] = h end
		if AC.Matches(r, query) and AC.PassesFilters(r) then groups[h][#groups[h] + 1] = r end
	end
	local searching = lower(query):match("%S") ~= nil
	local narrowing = searching or AC.FiltersActive()
	for _, h in ipairs(order) do
		local list = groups[h]
		if #list > 0 or not narrowing then
			local isCollapsed = collapsed[h] and not searching
			rows[#rows + 1] = { header = h, collapsed = isCollapsed and true or false, count = #list }
			if not isCollapsed then
				for _, r in ipairs(list) do rows[#rows + 1] = { recipe = r } end
			end
		end
	end
	return rows
end

function AC.ToggleHeader(profName, header)
	if not cdb then return end
	cdb.collapsed[profName] = cdb.collapsed[profName] or {}
	local t = cdb.collapsed[profName]
	if t[header] then t[header] = nil else t[header] = true end
	if AC.Refresh then AC.Refresh() end
end

-- Find a saved recipe by its spell ID (modern recipeID == cast spell) or name.
function AC.FindRecipe(spellID, spellName)
	if not cdb then return nil end
	for pname, p in pairs(cdb.professions) do
		for _, r in ipairs(p.recipes) do
			if (spellID and r.id == spellID) or (spellName and r.name == spellName) then return r, pname end
		end
	end
end

---------------------------------------------------------------------------
-- Repeat-craft status line (read-only: just listens to cast and chat events)
--
-- One "session" = one Create / Create All batch. The batch size is read once,
-- at the first cast, as GetRemainingRecasts() + 1 (the same formula the
-- client's own Professions UI uses). After that, "done" is counted here and
-- "left" is worked out as size - done, so a lagging remaining-recasts value
-- can't make the line jump around. Completions are counted from
-- UNIT_SPELLCAST_SUCCEEDED for the batch's spell, with the chat line
-- "You create: [item]" as a fallback. Each cast (by its cast GUID) is counted
-- once, and a chat line right after a counted SUCCEEDED is treated as its echo.
-- Recipes are matched by spell ID / name, never by table, so a rescan of the
-- open profession window during the batch doesn't reset anything.
---------------------------------------------------------------------------

local cast = { active = false, made = 0, total = nil, counted = {} }
AC.cast = cast
local STALE_AFTER = 8 -- seconds with no next cast after a completion = batch over
local ECHO_WINDOW = 1 -- seconds: a "You create" line this soon after a counted cast is that cast

local function remainingRecasts()
	local api = C_TradeSkillUI
	local n = api and num(try(api.GetRemainingRecasts))
	if not n and GetTradeskillRepeatCount then
		local c = num(try(GetTradeskillRepeatCount))
		if c then n = math.max(c - 1, 0) end
	end
	if n and n < 0 then n = 0 end
	return n
end

-- The batch's recipe, looked up fresh (rescans replace the saved tables).
local function castRecipe()
	if not cast.spellID and not cast.spellName then return nil end
	return AC.FindRecipe(cast.spellID, cast.spellName)
end

local function endSession()
	cast.active, cast.casting, cast.castGUID = false, false, nil
end

local function startSession(spellID, spellName, live)
	cast.active = true
	cast.spellID, cast.spellName = spellID, spellName
	cast.made = 0
	cast.counted = {}
	cast.lastCountAt, cast.lastCountBy = nil, nil
	cast.total = live and (live + 1) or nil
	cast.session = (cast.session or 0) + 1
end


-- Left in the batch, counting the one being cast now.
function AC.CastLeft()
	if not (cast.active and cast.total) then return nil end
	return math.max(cast.total - cast.made, 0)
end

local function scheduleStaleCheck()
	local session, made = cast.session, cast.made
	cast.lastDone = GetTime and GetTime() or 0
	after(STALE_AFTER, function()
		if cast.active and cast.session == session and cast.made == made and not cast.casting then
			endSession()
			if AC.UpdateCastLine then AC.UpdateCastLine() end
		end
	end)
end

function AC.CastText()
	if not cast.active then return nil end
	local r = castRecipe()
	if not r then return nil end
	local made = r.numMin == r.numMax and tostring(r.numMin or 1) or ((r.numMin or 1) .. "-" .. (r.numMax or 1))
	local what = (r.link or r.name) .. ((r.numMax or 1) > 1 and (" x" .. made) or "")
	local left = AC.CastLeft()
	if left then
		return format("Crafting %s: %d of %d done, %d left", what, cast.made, cast.total, left)
	end
	return format("Crafting %s: %d done", what, cast.made)
end

-- Count one finished craft. guid: the cast it belongs to (nil if unknown).
local function countSuccess(source, guid)
	local t = GetTime and GetTime() or 0
	if guid and cast.counted[guid] then return false end
	if source == "chat" and cast.lastCountBy == "cast" and cast.lastCountAt and t - cast.lastCountAt <= ECHO_WINDOW then
		return false -- the chat echo of a SUCCEEDED we already counted
	end
	if guid then cast.counted[guid] = true end
	cast.made = cast.made + 1
	cast.lastCountAt, cast.lastCountBy = t, source
	if cast.total and cast.made >= cast.total then endSession() return true end
	scheduleStaleCheck()
	return true
end

function AC.OnCastEvent(event, unit, castGUID, spellID)
	if unit ~= "player" or secret(spellID) or secret(castGUID) then return end
	if event == "UNIT_SPELLCAST_START" then
		local name = C_Spell and C_Spell.GetSpellName and str(try(C_Spell.GetSpellName, spellID))
		local r = AC.FindRecipe(spellID, name)
		if r then
			local live = remainingRecasts()
			local same = cast.active and ((cast.spellID and cast.spellID == spellID) or (name and cast.spellName == name))
			-- A new batch: different recipe, no batch running, or the client now
			-- reports more queued than this batch has left (a fresh Create All).
			if not same or (live and cast.total and live > cast.total - cast.made) then
				startSession(spellID, name, live)
			elseif not cast.total and live then
				cast.total = cast.made + live + 1
			end
			cast.casting, cast.castGUID = true, castGUID
		end
	elseif cast.active and ((cast.spellID and spellID == cast.spellID)) then
		if castGUID and cast.castGUID and castGUID ~= cast.castGUID then return end
		if event == "UNIT_SPELLCAST_SUCCEEDED" then
			cast.casting = false
			countSuccess("cast", castGUID or cast.castGUID)
		elseif event == "UNIT_SPELLCAST_INTERRUPTED" or event == "UNIT_SPELLCAST_FAILED" then
			endSession()
		end
	end
	if AC.UpdateCastLine then AC.UpdateCastLine() end
end

-- "You create: [Tin Bar]." / "You create: [Bronze Bar]x2." -> item ID, or nil.
local function createdPrefixes()
	local t = {}
	for _, g in ipairs({ LOOT_ITEM_CREATED_SELF, LOOT_ITEM_CREATED_SELF_MULTIPLE }) do
		local pre = type(g) == "string" and g:match("^(.-)%%s")
		if pre and pre ~= "" then t[#t + 1] = pre end
	end
	if #t == 0 then t[1] = "You create: " end
	return t
end

function AC.ParseCreated(msg)
	if type(msg) ~= "string" or secret(msg) then return nil end
	for _, pre in ipairs(createdPrefixes()) do
		if msg:sub(1, #pre) == pre then return itemIDFromLink(msg) end
	end
	return nil
end

function AC.OnChatCreate(msg)
	if not cast.active then return end
	local id = AC.ParseCreated(msg)
	if not id then return end
	local r = castRecipe()
	if not (r and r.itemID == id) then return end
	-- Each completed craft prints one line, even when it makes more than one.
	countSuccess("chat", cast.castGUID)
	if AC.UpdateCastLine then AC.UpdateCastLine() end
end

---------------------------------------------------------------------------
-- The Cookbook window
---------------------------------------------------------------------------

local frame, ui
local selectedProf, selectedRecipe
local ROW_H = 16
local LIST_W = 250

-- Item tooltips use our own tooltip frame, not GameTooltip. Only GameTooltip has
-- Blizzard's automatic compare turned on (supportsItemComparison), and on Forever
-- that compare can pair the item with a profession tool from your bags (Mining
-- Pick as "Equipped With") while you craft. So Blizzard's compare never runs for
-- Cookbook items; we draw our own compare from the gear you actually have on
-- (GetInventoryItemLink), using the same rule as the default UI: shift held, or
-- "always compare items" on. Nothing here touches GameTooltip, ShoppingTooltip1/2
-- or the comparison manager, so there is nothing to taint.
local SLOTS_FOR = {
	INVTYPE_HEAD = { 1 }, INVTYPE_NECK = { 2 }, INVTYPE_SHOULDER = { 3 }, INVTYPE_BODY = { 4 },
	INVTYPE_CHEST = { 5 }, INVTYPE_ROBE = { 5 }, INVTYPE_WAIST = { 6 }, INVTYPE_LEGS = { 7 },
	INVTYPE_FEET = { 8 }, INVTYPE_WRIST = { 9 }, INVTYPE_HAND = { 10 },
	INVTYPE_FINGER = { 11, 12 }, INVTYPE_TRINKET = { 13, 14 }, INVTYPE_CLOAK = { 15 },
	INVTYPE_WEAPON = { 16, 17 }, INVTYPE_2HWEAPON = { 16, 17 }, INVTYPE_WEAPONMAINHAND = { 16 },
	INVTYPE_WEAPONOFFHAND = { 17 }, INVTYPE_SHIELD = { 17 }, INVTYPE_HOLDABLE = { 17 },
	INVTYPE_RANGED = { 18 }, INVTYPE_RANGEDRIGHT = { 18 }, INVTYPE_THROWN = { 18 }, INVTYPE_RELIC = { 18 },
	INVTYPE_TABARD = { 19 },
}
AC.COMPARE_SLOTS = SLOTS_FOR

function AC.EquipLoc(item)
	if item == nil then return nil end
	local gi = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
	if not gi then return nil end
	local ok, id, _, _, loc = pcall(gi, item)
	if ok and id and type(loc) == "string" and loc ~= "" then return loc end
end

-- { { slot = 16, link = ... }, ... } for what you are wearing in the slot(s) the item goes in.
function AC.CompareItems(item)
	local slots = SLOTS_FOR[AC.EquipLoc(item) or ""]
	local found = {}
	if not slots or not GetInventoryItemLink then return found end
	for _, slot in ipairs(slots) do
		local ok, link = pcall(GetInventoryItemLink, "player", slot)
		if ok and type(link) == "string" and link ~= "" and not secret(link) then
			found[#found + 1] = { slot = slot, link = link }
		end
	end
	return found
end

function AC.ShouldCompare()
	if IsModifiedClick then
		local ok, v = pcall(IsModifiedClick, "COMPAREITEMS")
		if ok and v then return true end
	elseif IsShiftKeyDown and IsShiftKeyDown() then
		return true
	end
	if GetCVarBool then
		local ok, v = pcall(GetCVarBool, "alwaysCompareItems")
		if ok and v then return true end
	end
	return false
end

local itemTip, compareTips, tipWatcher = nil, {}, nil

local function makeTip(name, templates)
	for _, t in ipairs(templates) do
		local ok, f = pcall(CreateFrame, "GameTooltip", name, UIParent, t)
		if ok and f then
			if f.SetFrameStrata then f:SetFrameStrata("TOOLTIP") end
			if f.SetClampedToScreen then f:SetClampedToScreen(true) end
			f:Hide()
			return f
		end
	end
end

local function getItemTip()
	if itemTip == nil then
		itemTip = makeTip("AlchemistsCookbookTooltip", { "GameTooltipTemplate" }) or false
		if itemTip then
			itemTip:HookScript("OnHide", function() for _, c in ipairs(compareTips) do c:Hide() end end)
			tipWatcher = CreateFrame("Frame")
			tipWatcher:RegisterEvent("MODIFIER_STATE_CHANGED")
			tipWatcher:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
			tipWatcher:SetScript("OnEvent", function() if itemTip:IsShown() then AC.UpdateCompare() end end)
		end
	end
	return itemTip or nil
end

local function hasHeader(c)
	return type(c.CompareHeader) == "table" and type(c.CompareHeader.Label) == "table"
end

local function getCompareTip(i)
	local c = compareTips[i]
	if c == nil then
		c = makeTip("AlchemistsCookbookCompareTooltip" .. i, { "ShoppingTooltipTemplate", "GameTooltipTemplate" })
		if not c then return nil end
		if not hasHeader(c) then
			local fs = c:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
			fs:SetPoint("BOTTOMLEFT", c, "TOPLEFT", 4, 2)
			c.acHeader = fs
		end
		compareTips[i] = c
	end
	return c
end
AC._compareTips = compareTips

local function setCompareHeader(c)
	local text = (type(EQUIPPED) == "string" and EQUIPPED ~= "") and EQUIPPED or "Equipped"
	if hasHeader(c) then
		c.CompareHeader.Label:SetText(text)
		local w = c.CompareHeader.Label:GetWidth()
		if type(w) == "number" then c.CompareHeader:SetWidth(w + 30) end
		c.CompareHeader:Show()
	elseif c.acHeader then
		c.acHeader:SetText(text)
		c.acHeader:Show()
	end
end

-- Shows the compare tooltips for the item in our tooltip (or hides them).
function AC.UpdateCompare()
	for _, c in ipairs(compareTips) do c:Hide() end
	local tip = itemTip
	if not tip or not tip:IsShown() or tip.acItem == nil or not AC.ShouldCompare() then return 0 end
	local shown = {}
	for i, e in ipairs(AC.CompareItems(tip.acItem)) do
		local c = getCompareTip(i)
		if c then
			c:SetOwner(tip, "ANCHOR_NONE")
			c:ClearAllPoints()
			local ok = pcall(c.SetInventoryItem, c, "player", e.slot)
			if not ok or (c.NumLines and (c:NumLines() or 0) == 0) then
				pcall(c.SetHyperlink, c, e.link:match("|H(.-)|h") or e.link)
			end
			setCompareHeader(c)
			c.acSlot, c.acLink = e.slot, e.link
			c:Show()
			shown[#shown + 1] = c
		end
	end
	if #shown == 0 then return 0 end
	local total = 0
	for _, c in ipairs(shown) do total = total + (tonumber(c:GetWidth()) or 0) end
	local right, left = tonumber(tip:GetRight()), tonumber(tip:GetLeft())
	local screen = tonumber(GetScreenWidth and GetScreenWidth()) or 0
	local onLeft = right and screen > 0 and right + total > screen and left and left >= total
	for i, c in ipairs(shown) do
		local rel = i == 1 and tip or shown[i - 1]
		if onLeft then c:SetPoint("TOPRIGHT", rel, "TOPLEFT", 0, 0)
		else c:SetPoint("TOPLEFT", rel, "TOPRIGHT", 0, 0) end
	end
	return #shown
end

-- extra(tip), when given, adds lines of another add-on's (Korwin Economy) before the tooltip is shown.
local function tooltipFor(owner, link, itemID, count, extra)
	local tip = getItemTip() or GameTooltip
	if not tip then return end
	if GameTooltip and tip ~= GameTooltip then GameTooltip:Hide() end
	tip:SetOwner(owner, "ANCHOR_RIGHT")
	tip.acItem = nil
	if link and link:find("|H", 1, true) then
		pcall(tip.SetHyperlink, tip, link:match("|H(.-)|h") or link)
		tip.acItem = itemID or (link:find("|Hitem:", 1, true) and link) or nil
	elseif itemID then
		if tip.SetItemByID then pcall(tip.SetItemByID, tip, itemID)
		else pcall(tip.SetHyperlink, tip, "item:" .. itemID) end
		tip.acItem = itemID
	else
		return tip:Hide()
	end
	AC.AddAuctionatorTip(tip, link, itemID, count)
	if extra then pcall(extra, tip) end
	AC.NoteHover(num(itemID) or itemIDFromLink(link))
	tip:Show()
	if tip ~= GameTooltip then AC.UpdateCompare() end
end
AC._tooltipFor = tooltipFor

local function hideTooltip()
	AC.NoteHover(nil)
	if GameTooltip then GameTooltip:Hide() end
	if itemTip then itemTip:Hide() end
	for _, c in ipairs(compareTips) do c:Hide() end
end

local function label(parent, font, text, width)
	local fs = parent:CreateFontString(nil, "ARTWORK", font or "GameFontHighlight")
	fs:SetJustifyH("LEFT")
	if width then fs:SetWidth(width) end
	if text then fs:SetText(text) end
	return fs
end

local function pushButton(parent, text, width, onClick)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(width or 110, 22)
	b:SetText(text)
	b:SetScript("OnClick", onClick)
	return b
end

local function savePosition()
	if not frame then return end
	local point, _, relPoint, x, y = frame:GetPoint()
	if point then db.pos = { point, relPoint, x, y } end
end

function AC.ApplyLayout()
	if not frame then return end
	frame:SetScale(db.scale or 1)
	frame:ClearAllPoints()
	if type(db.pos) == "table" and db.pos[1] then
		frame:SetPoint(db.pos[1], UIParent, db.pos[2] or db.pos[1], db.pos[3] or 0, db.pos[4] or 0)
	else
		frame:SetPoint("CENTER", UIParent, "CENTER", 0, 40)
	end
end

local function colorText(text, rgb)
	return format("|cff%02x%02x%02x%s|r", rgb[1] * 255, rgb[2] * 255, rgb[3] * 255, text)
end

local function buildFrame()
	frame = CreateFrame("Frame", "AlchemistsCookbookFrame", UIParent, "BackdropTemplate")
	frame:Hide()
	frame:SetSize(660, 450)
	frame:SetFrameStrata("HIGH")
	frame:SetToplevel(true)
	frame:SetClampedToScreen(true)
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetScript("OnDragStart", function(self) self:StartMoving() end)
	frame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() savePosition() end)
	if frame.SetBackdrop then
		frame:SetBackdrop({
			bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
			edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
			tile = true, tileSize = 32, edgeSize = 32,
			insets = { left = 11, right = 12, top = 12, bottom = 11 },
		})
	end
	-- Esc closes it.
	if type(UISpecialFrames) == "table" then
		local found
		for _, n in ipairs(UISpecialFrames) do if n == "AlchemistsCookbookFrame" then found = true end end
		if not found then table.insert(UISpecialFrames, "AlchemistsCookbookFrame") end
	end
	ui = {}
	AC._ui = ui -- tests

	local title = label(frame, "GameFontNormalLarge", AC.NAME)
	title:SetPoint("TOPLEFT", 20, -18)
	ui.title = title
	ui.rank = label(frame, "GameFontHighlightSmall", "")
	ui.rank:SetPoint("LEFT", title, "RIGHT", 10, 0)

	local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", -6, -6)
	close:SetScript("OnClick", function() frame:Hide() end)
	ui.close = close

	-- Buttons for the optional add-ons, shown only when that add-on is loaded and its switch is on.
	local function tipOnEnter(text)
		return function(self)
			if not GameTooltip then return end
			GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
			GameTooltip:ClearLines()
			GameTooltip:AddLine(text, 1, 1, 1, true)
			GameTooltip:Show()
		end
	end
	ui.treeBtn = pushButton(frame, "Item Tree", 70, function()
		local r = selectedRecipe
		if not (r and AC.OpenItemTree(r.itemID)) then out("Pick a recipe that makes an item first, then Item Tree can show its tree.") end
	end)
	ui.treeBtn:SetSize(70, 20)
	ui.treeBtn:SetPoint("TOPRIGHT", close, "TOPLEFT", 0, -6)
	ui.treeBtn:SetScript("OnEnter", tipOnEnter("Open Item Tree on what this recipe makes. Or hold Ctrl and right-click any item here (the click you chose in Item Tree), "
		.. "or press your Item Tree key while hovering one."))
	ui.treeBtn:SetScript("OnLeave", hideTooltip)
	ui.treeBtn:Hide()
	ui.korwinBtn = pushButton(frame, "Korwin", 56, function()
		local open = type(SlashCmdList) == "table" and SlashCmdList.KORWINECONOMY
		if type(open) == "function" then pcall(open, "") end
	end)
	ui.korwinBtn:SetSize(56, 20)
	ui.korwinBtn:SetPoint("RIGHT", ui.treeBtn, "LEFT", -2, 0)
	ui.korwinBtn:SetScript("OnEnter", tipOnEnter("Open Korwin Economy's recipe report."))
	ui.korwinBtn:SetScript("OnLeave", hideTooltip)
	ui.korwinBtn:Hide()

	-- Profession tabs (one button per saved profession).
	ui.tabs = {}
	ui.tabBar = CreateFrame("Frame", nil, frame)
	ui.tabBar:SetPoint("TOPLEFT", 18, -40)
	ui.tabBar:SetSize(620, 24)

	-- Search.
	local search = CreateFrame("EditBox", "AlchemistsCookbookSearch", frame, "InputBoxTemplate")
	search:SetSize(LIST_W - 60, 20)
	search:SetAutoFocus(false)
	search:SetPoint("TOPLEFT", 64, -72)
	local sl = label(frame, "GameFontNormalSmall", "Search:")
	sl:SetPoint("RIGHT", search, "LEFT", -8, 0)
	search:SetScript("OnTextChanged", function() AC.Refresh() end)
	search:SetScript("OnEscapePressed", function(self) self:SetText("") self:ClearFocus() end)
	search:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
	ui.search = search

	-- Filter checkboxes, top right of the window, across from search.
	local function filterBox(key, text, x)
		local cb = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
		cb:SetSize(22, 22)
		cb:SetPoint("TOPLEFT", frame, "TOPRIGHT", x, -71)
		local fs = label(cb, "GameFontHighlightSmall", text)
		fs:SetPoint("LEFT", cb, "RIGHT", 1, 1)
		cb:SetScript("OnClick", function(self) AC.SetFilter(key, self:GetChecked() and true or false) end)
		cb:SetScript("OnEnter", function(self)
			if not GameTooltip then return end
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:ClearLines()
			if key == "skillup" then
				GameTooltip:AddLine("Only recipes that can still raise your skill (orange, yellow or green). Hides grey.", 1, 1, 1, true)
			elseif key == "have" then
				GameTooltip:AddLine("Only recipes you can make at least one of right now.", 1, 1, 1, true)
			else
				GameTooltip:AddLine("Have materials also counts what's in your bank (as of your last bank visit).", 1, 1, 1, true)
			end
			GameTooltip:Show()
		end)
		cb:SetScript("OnLeave", hideTooltip)
		return cb
	end
	ui.fSkill = filterBox("skillup", "Skill-ups only", -330)
	ui.fHave = filterBox("have", "Have materials", -215)
	ui.fBank = filterBox("haveBank", "+ bank", -95)

	-- Recipe list.
	local scroll = CreateFrame("ScrollFrame", "AlchemistsCookbookList", frame, "UIPanelScrollFrameTemplate")
	scroll:SetPoint("TOPLEFT", 20, -98)
	scroll:SetSize(LIST_W, 300)
	local child = CreateFrame("Frame", nil, scroll)
	child:SetSize(LIST_W, 10)
	scroll:SetScrollChild(child)
	ui.scroll, ui.list, ui.rows = scroll, child, {}

	ui.empty = label(frame, "GameFontDisable", "", LIST_W)
	ui.empty:SetPoint("TOPLEFT", scroll, "TOPLEFT", 4, -4)

	-- Details.
	local d = CreateFrame("Frame", nil, frame)
	d:SetPoint("TOPLEFT", scroll, "TOPRIGHT", 34, 0)
	d:SetSize(330, 300)
	ui.detail = d
	local icon = CreateFrame("Button", nil, d)
	icon:SetSize(36, 36)
	icon:SetPoint("TOPLEFT", 0, 0)
	icon.tex = icon:CreateTexture(nil, "ARTWORK")
	icon.tex:SetAllPoints()
	icon:RegisterForClicks("LeftButtonUp", "RightButtonUp")
	icon:SetScript("OnClick", function(_, button)
		local r = selectedRecipe
		if r and button then AC.ModifiedItemClick(r.link, r.itemID) end
	end)
	icon:SetScript("OnEnter", function(self)
		local r = selectedRecipe
		if r then tooltipFor(self, r.link or r.spellLink, r.itemID, r.numMin, function(tip) AC.KorwinTooltipExtra(tip, r, r.itemID, false) end) end
	end)
	icon:SetScript("OnLeave", hideTooltip)
	ui.icon = icon
	ui.dName = label(d, "GameFontNormal", "", 280)
	ui.dName:SetPoint("TOPLEFT", icon, "TOPRIGHT", 8, -2)
	ui.dMakes = label(d, "GameFontHighlightSmall", "", 280)
	ui.dMakes:SetPoint("TOPLEFT", ui.dName, "BOTTOMLEFT", 0, -4)
	ui.dTools = label(d, "GameFontHighlightSmall", "", 330)
	ui.dTools:SetPoint("TOPLEFT", icon, "BOTTOMLEFT", 0, -8)
	ui.dCraft = label(d, "GameFontNormal", "", 330)
	ui.dCraft:SetPoint("TOPLEFT", ui.dTools, "BOTTOMLEFT", 0, -6)
	ui.rhead = label(d, "GameFontNormalSmall", "Reagents", 330)
	ui.rhead:SetPoint("TOPLEFT", ui.dCraft, "BOTTOMLEFT", 0, -10)
	ui.reagents = {}
	-- To Craft / Profit, shown under the reagents only when Auctionator is loaded.
	ui.dCost = label(d, "GameFontHighlightSmall", "", 330)
	ui.dCost:SetPoint("TOPLEFT", ui.rhead, "BOTTOMLEFT", 0, -6)
	ui.dCost:Hide()
	-- Korwin Economy's cost / profit summary, only when it is loaded (hover for the full breakdown).
	local kb = CreateFrame("Frame", nil, d)
	kb:SetSize(330, 14)
	kb:EnableMouse(true)
	kb.text = label(kb, "GameFontHighlightSmall", "", 330)
	kb.text:SetPoint("TOPLEFT", 0, 0)
	kb.text:SetWordWrap(false)
	kb:SetScript("OnEnter", function(self) if selectedRecipe then AC.ShowKorwinTooltip(self, selectedRecipe) end end)
	kb:SetScript("OnLeave", hideTooltip)
	kb:Hide()
	ui.dKorwin = kb

	-- Footer: saved time + repeat-craft status.
	ui.saved = label(frame, "GameFontDisableSmall", "", 620)
	ui.saved:SetPoint("BOTTOMLEFT", 20, 36)
	ui.castLine = label(frame, "GameFontHighlightSmall", "", 620)
	ui.castLine:SetPoint("BOTTOMLEFT", 20, 20)

	frame:SetScript("OnShow", function(self)
		self:RegisterEvent("BAG_UPDATE_DELAYED")
		self:RegisterEvent("GET_ITEM_INFO_RECEIVED")
		AC.Refresh()
	end)
	frame:SetScript("OnHide", function(self)
		self:UnregisterEvent("BAG_UPDATE_DELAYED")
		self:UnregisterEvent("GET_ITEM_INFO_RECEIVED")
		hideTooltip()
		if ui.search then ui.search:ClearFocus() end
	end)
	local refreshQueued
	frame:SetScript("OnEvent", function()
		if refreshQueued then return end
		refreshQueued = true
		after(0.2, function() refreshQueued = false if frame:IsShown() then AC.Refresh() end end)
	end)
	AC.ApplyLayout()
	return frame
end

local function getRow(i)
	local row = ui.rows[i]
	if row then return row end
	row = CreateFrame("Button", nil, ui.list)
	row:SetSize(LIST_W - 4, ROW_H)
	row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
	row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
	row.text = label(row, "GameFontHighlightSmall", "", LIST_W - 44)
	row.text:SetPoint("LEFT", 4, 0)
	row.count = label(row, "GameFontHighlightSmall", "", 40)
	row.count:SetPoint("RIGHT", -2, 0)
	row.count:SetJustifyH("RIGHT")
	row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
	row:SetScript("OnClick", function(self, button)
		local r = self.data and self.data.recipe
		-- Shift / Ctrl / Alt clicks on a recipe go to the game's item click (Item Tree opens its tree there)
		if r and AC.ModifiedItemClick(r.link, r.itemID) then return end
		if button == "RightButton" then return end
		if self.data and self.data.header then AC.ToggleHeader(selectedProf, self.data.header)
		elseif self.data then selectedRecipe = self.data.recipe AC.Refresh() end
	end)
	row:SetScript("OnEnter", function(self)
		local r = self.data and self.data.recipe
		if r then tooltipFor(self, r.link or r.spellLink, r.itemID, r.numMin, function(tip) AC.KorwinTooltipExtra(tip, r, r.itemID, false) end) end
	end)
	row:SetScript("OnLeave", hideTooltip)
	ui.rows[i] = row
	return row
end

local function getReagentRow(i)
	local row = ui.reagents[i]
	if row then return row end
	row = CreateFrame("Button", nil, ui.detail)
	row:SetSize(330, 20)
	row:SetPoint("TOPLEFT", ui.rhead, "BOTTOMLEFT", 0, -4 - (i - 1) * 22)
	row.icon = row:CreateTexture(nil, "ARTWORK")
	row.icon:SetSize(18, 18)
	row.icon:SetPoint("LEFT", 0, 0)
	row.text = label(row, "GameFontHighlightSmall", "", 190)
	row.text:SetPoint("LEFT", row.icon, "RIGHT", 6, 0)
	row.have = label(row, "GameFontHighlightSmall", "", 130)
	row.have:SetPoint("RIGHT", 0, 0)
	row.have:SetJustifyH("RIGHT")
	row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
	row:SetScript("OnClick", function(self, button)
		local g = self.data
		if g and button then AC.ModifiedItemClick(g.link, g.id) end
	end)
	row:SetScript("OnEnter", function(self)
		local g = self.data
		if g then tooltipFor(self, g.link, g.id, g.count, function(tip) AC.KorwinTooltipExtra(tip, selectedRecipe, g.id, true) end) end
	end)
	row:SetScript("OnLeave", hideTooltip)
	ui.reagents[i] = row
	return row
end

local function refreshTabs(names)
	for i, name in ipairs(names) do
		local b = ui.tabs[i]
		if not b then
			b = pushButton(ui.tabBar, name, 100, function(self) selectedProf = self.prof selectedRecipe = nil AC.Refresh() end)
			b:SetSize(100, 22)
			b:SetPoint("TOPLEFT", (i - 1) * 102, 0)
			ui.tabs[i] = b
		end
		b.prof = name
		b:SetText(name)
		b:Show()
		if name == selectedProf then b:Disable() else b:Enable() end
	end
	for i = #names + 1, #ui.tabs do ui.tabs[i]:Hide() end
end

local function refreshDetail()
	local r = selectedRecipe
	if not r then
		ui.icon:Hide()
		ui.dName:SetText(selectedProf and "Pick a recipe on the left." or "")
		ui.dMakes:SetText("")
		ui.dTools:SetText("")
		ui.dCraft:SetText("")
		ui.rhead:Hide()
		for _, row in ipairs(ui.reagents) do row:Hide() end
		if ui.dCost then ui.dCost:SetText("") ui.dCost:Hide() end
		if ui.dKorwin then ui.dKorwin:Hide() end
		return
	end
	ui.icon:Show()
	ui.icon.tex:SetTexture(r.icon or 134400)
	ui.dName:SetText(colorText(r.name, DIFF_COLOR[r.difficulty] or DIFF_COLOR.trivial))
	local made = r.numMin == r.numMax and tostring(r.numMin or 1) or ((r.numMin or 1) .. "-" .. (r.numMax or 1))
	ui.dMakes:SetText("Makes " .. made .. ((r.link and (" " .. r.link)) or "") .. "  |cff888888(" .. (r.difficulty or "") .. ")|r")
	ui.dTools:SetText(#(r.tools or {}) > 0 and ("Requires: " .. table.concat(r.tools, ", ")) or "")
	local bags, all, has = AC.Craftable(r)
	if not has then ui.dCraft:SetText("No reagents needed.")
	elseif all > bags then ui.dCraft:SetText(format("You can make %d now (%d counting your bank).", bags, all))
	else ui.dCraft:SetText(format("You can make %d now.", bags)) end
	ui.rhead:SetShown(#r.reagents > 0)
	for i, g in ipairs(r.reagents) do
		local row = getReagentRow(i)
		row.data = g
		if g.id and (not g.name or not g.link or not g.icon) then
			local n, l, ic = itemInfo(g.id)
			g.name, g.link, g.icon = g.name or n, g.link or l, g.icon or ic
		end
		row.icon:SetTexture(g.icon or 134400)
		row.text:SetText(g.link or g.name or ("item " .. tostring(g.id)))
		local b, a = AC.CountItem(g.id, g.name)
		local need = g.count or 1
		local col = b >= need and "|cff20ff20" or (a >= need and "|cffffd100" or "|cffff4040")
		local bank = a > b and format(" |cff888888(+%d bank)|r", a - b) or ""
		row.have:SetText(format("%shave %d|r / need %d%s", col, b, need, bank))
		row:Show()
	end
	for i = #r.reagents + 1, #ui.reagents do ui.reagents[i]:Hide() end
	local price = AC.CraftPriceText(r)
	if price and ui.dCost then
		ui.dCost:ClearAllPoints()
		if #r.reagents > 0 then
			ui.dCost:SetPoint("TOPLEFT", getReagentRow(#r.reagents), "BOTTOMLEFT", 0, -6)
		else
			ui.dCost:SetPoint("TOPLEFT", ui.dCraft, "BOTTOMLEFT", 0, -8)
		end
		ui.dCost:SetHeight(price:find("\n", 1, true) and 28 or 14)
		ui.dCost:SetText(price)
		ui.dCost:Show()
	elseif ui.dCost then
		ui.dCost:SetText("")
		ui.dCost:Hide()
	end
	AC.RefreshKorwinBlock(r)
end

-- Korwin Economy's lines go under Auctionator's (or under the reagents when there are none). The number of
-- lines shrinks for recipes with many reagents so the block never runs into the footer.
function AC.RefreshKorwinBlock(r)
	local kb = ui and ui.dKorwin
	if not kb then return end
	local lines
	if r and AC.IntegrationOn("korwin") then
		local used = #r.reagents * 22 + ((ui.dCost and ui.dCost:IsShown()) and 34 or 0)
		local room = floor((164 - used) / 14)
		if room < 2 then room = 2 elseif room > 5 then room = 5 end
		lines = AC.KorwinLines(r, room)
	end
	if not lines or #lines == 0 then kb:Hide() return end
	kb:ClearAllPoints()
	if ui.dCost and ui.dCost:IsShown() then
		kb:SetPoint("TOPLEFT", ui.dCost, "BOTTOMLEFT", 0, -6)
	elseif #r.reagents > 0 then
		kb:SetPoint("TOPLEFT", getReagentRow(#r.reagents), "BOTTOMLEFT", 0, -6)
	else
		kb:SetPoint("TOPLEFT", ui.dCraft, "BOTTOMLEFT", 0, -8)
	end
	kb:SetHeight(#lines * 14)
	kb.text:SetHeight(#lines * 14)
	kb.text:SetText(table.concat(lines, "\n"))
	kb:Show()
end

function AC.UpdateCastLine()
	if not ui then return end
	ui.castLine:SetText(AC.CastText() or "")
end

function AC.Refresh()
	if not (frame and ui and frame:IsShown()) then return end
	local names = AC.ProfessionNames()
	if selectedProf and not cdb.professions[selectedProf] then selectedProf, selectedRecipe = nil, nil end
	selectedProf = selectedProf or names[1]
	refreshTabs(names)
	local p = selectedProf and cdb.professions[selectedProf]
	-- A rescan replaces the recipe tables; keep the same recipe selected.
	if selectedRecipe and p then
		local found
		for _, r in ipairs(p.recipes) do
			if r == selectedRecipe then found = r break end
			if not found and ((selectedRecipe.id and r.id == selectedRecipe.id) or (not selectedRecipe.id and r.name == selectedRecipe.name)) then found = r end
		end
		selectedRecipe = found
	elseif not p then
		selectedRecipe = nil
	end
	if p then
		ui.rank:SetText(format("%s %d/%d", selectedProf, p.rank or 0, p.maxRank or 0))
		ui.saved:SetText(format("%d recipes, saved %s. Open %s once in a while to keep this list current.",
			#p.recipes, (date and p.scannedAt and p.scannedAt > 0) and date("%b %d %H:%M", p.scannedAt) or "earlier", selectedProf))
	else
		ui.rank:SetText("")
		ui.saved:SetText("")
	end
	local su, hv, bk = AC.Filters()
	ui.fSkill:SetChecked(su)
	ui.fHave:SetChecked(hv)
	ui.fBank:SetChecked(bk)
	-- "+ bank" only makes sense with Have materials, so it's hidden until then (its value is kept).
	if hv then ui.fBank:Show() else ui.fBank:Hide() end
	local rows = AC.BuildRows(selectedProf, ui.search:GetText())
	AC._rows = rows -- tests
	if #names == 0 then
		ui.empty:SetText("Nothing saved yet. Open each of your professions once (the normal way) and the Cookbook will remember it.")
	elseif #rows == 0 then
		local on = AC.ActiveFilterNames()
		local searching = (ui.search:GetText() or ""):match("%S")
		if #on > 0 then
			ui.empty:SetText(format("Nothing in %s matches %s%s right now. Untick a filter%s to see more.",
				selectedProf or "this profession", searching and "your search and " or "", table.concat(on, " + "),
				searching and " or clear the search" or ""))
		else
			ui.empty:SetText("No recipes match your search.")
		end
	else
		ui.empty:SetText("")
	end
	for i, data in ipairs(rows) do
		local row = getRow(i)
		row.data = data
		if data.header then
			row.text:SetText((data.collapsed and "|cffffd100[+]|r " or "|cffffd100[-]|r ") .. "|cffffd100" .. data.header .. "|r")
			row.count:SetText("")
		else
			local r = data.recipe
			local sel = r == selectedRecipe and "> " or "   "
			row.text:SetText(sel .. colorText(r.name, DIFF_COLOR[r.difficulty] or DIFF_COLOR.trivial))
			local n = AC.Craftable(r)
			row.count:SetText(n > 0 and ("[" .. n .. "]") or "")
		end
		row:Show()
	end
	for i = #rows + 1, #ui.rows do ui.rows[i]:Hide() ui.rows[i].data = nil end
	ui.list:SetHeight(math.max(10, #rows * ROW_H))
	refreshDetail()
	AC.UpdateCastLine()
	AC.RefreshIntegrationButtons()
end

-- Item Tree / Korwin buttons at the top right: only for add-ons that are loaded and switched on here.
function AC.RefreshIntegrationButtons()
	if not ui then return end
	local tree = AC.IntegrationOn("itemtree")
	ui.treeBtn:SetShown(tree)
	if tree then
		if selectedRecipe and num(selectedRecipe.itemID) then ui.treeBtn:Enable() else ui.treeBtn:Disable() end
	end
	ui.korwinBtn:SetShown(AC.IntegrationOn("korwin") and type(SlashCmdList) == "table" and type(SlashCmdList.KORWINECONOMY) == "function")
end

function AC.Show(prof)
	if not db then return end
	if not frame then buildFrame() end
	if prof then
		for _, n in ipairs(AC.ProfessionNames()) do
			if n:lower() == prof:lower() or n:lower():find(prof:lower(), 1, true) == 1 then selectedProf, selectedRecipe = n, nil end
		end
	end
	frame:Show()
	AC.Refresh()
end
function AC.Hide() if frame then frame:Hide() end end
function AC.Toggle()
	if frame and frame:IsShown() then frame:Hide() else AC.Show() end
end
function AC.IsShown() return frame and frame:IsShown() or false end

AC.OnStored = function(name, isNew)
	if isNew then out("Saved %s. Open the Cookbook with /acook to browse it anytime.", name) end
	if frame and frame:IsShown() then AC.Refresh() end
end

function AlchemistsCookbook_Binding()
	AC.Toggle()
end
BINDING_HEADER_ALCHEMISTSCOOKBOOK = "Alchemist's Cookbook"
BINDING_NAME_ALCHEMISTSCOOKBOOK_TOGGLE = "Open / close the Cookbook"

---------------------------------------------------------------------------
-- Minimap button (self-contained, no libraries)
---------------------------------------------------------------------------

local button
local SQUARE = { SQUARE = true, CORNER_TOPLEFT = true, CORNER_TOPRIGHT = true, CORNER_BOTTOMLEFT = true, CORNER_BOTTOMRIGHT = true }

local function placeButton()
	if not (button and Minimap) then return end
	local a = math.rad(db.minimap.angle or 200)
	local x, y = math.cos(a), math.sin(a)
	local w = (Minimap:GetWidth() or 140) / 2 + 5
	local h = (Minimap:GetHeight() or 140) / 2 + 5
	local shape = GetMinimapShape and GetMinimapShape() or "ROUND"
	if SQUARE[shape] then
		local diag = math.sqrt(2 * w * w) - 10
		x = math.max(-w, math.min(x * diag, w))
		y = math.max(-h, math.min(y * diag, h))
	else
		x, y = x * w, y * h
	end
	button:ClearAllPoints()
	button:SetPoint("CENTER", Minimap, "CENTER", x, y)
end

local function dragUpdate()
	local mx, my = Minimap:GetCenter()
	local px, py = GetCursorPosition()
	local scale = Minimap:GetEffectiveScale()
	px, py = px / scale, py / scale
	db.minimap.angle = math.deg(math.atan2(py - my, px - mx)) % 360
	placeButton()
end

local function showButtonTooltip(self)
	if not GameTooltip then return end
	GameTooltip:SetOwner(self, "ANCHOR_LEFT")
	GameTooltip:ClearLines()
	GameTooltip:AddLine(AC.NAME)
	local names = AC.ProfessionNames()
	GameTooltip:AddDoubleLine("Saved:", #names > 0 and table.concat(names, ", ") or "none yet", 1, 0.82, 0, 1, 1, 1)
	local c = AC.CastText()
	if c then GameTooltip:AddLine(c, 0.6, 1, 0.6, true) end
	GameTooltip:AddLine(" ")
	GameTooltip:AddLine("Left-click: open / close the Cookbook", 0.8, 0.8, 0.8)
	GameTooltip:AddLine("Right-click or shift-click: settings", 0.8, 0.8, 0.8)
	GameTooltip:AddLine("Drag: move button   /acook: commands", 0.8, 0.8, 0.8)
	GameTooltip:Show()
end

-- Trade_Alchemy (FileDataID 136240) and INV_Misc_Book_09 (133741) were both
-- checked present in the Forever 1.60.1 client data.
AC.ICON = 136240
AC.ICON_FALLBACK = 133741
function AC.SetButtonIcon(icon)
	local set = icon:SetTexture(AC.ICON)
	if set ~= false and icon:GetTexture() then
		icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
		return "alchemy"
	end
	icon:SetTexture(AC.ICON_FALLBACK)
	icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	return "fallback"
end

local function createButton()
	if button or not Minimap then return end
	button = CreateFrame("Button", "AlchemistsCookbookMinimapButton", Minimap)
	button:SetSize(31, 31)
	button:SetFrameStrata("MEDIUM")
	button:SetFrameLevel(8)
	button:RegisterForClicks("LeftButtonUp", "RightButtonUp", "MiddleButtonUp")
	button:RegisterForDrag("LeftButton")
	button:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
	local bg = button:CreateTexture(nil, "BACKGROUND")
	bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
	bg:SetSize(20, 20)
	bg:SetPoint("TOPLEFT", 7, -5)
	local icon = button:CreateTexture(nil, "ARTWORK")
	AC.SetButtonIcon(icon)
	icon:SetSize(17, 17)
	icon:SetPoint("TOPLEFT", 7, -6)
	button.icon = icon
	local border = button:CreateTexture(nil, "OVERLAY")
	border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
	border:SetSize(53, 53)
	border:SetPoint("TOPLEFT")
	button:SetScript("OnClick", function(_, mouse)
		if mouse == "RightButton" or mouse == "MiddleButton" or (IsShiftKeyDown and IsShiftKeyDown()) then
			AC.OpenOptions()
		else
			AC.Toggle()
		end
	end)
	button:SetScript("OnDragStart", function(self)
		self:SetScript("OnUpdate", dragUpdate)
		hideTooltip()
	end)
	button:SetScript("OnDragStop", function(self)
		self:SetScript("OnUpdate", nil)
		placeButton()
	end)
	button:SetScript("OnEnter", showButtonTooltip)
	button:SetScript("OnLeave", hideTooltip)
	placeButton()
	if db.minimap.hide then button:Hide() else button:Show() end
end
AC.CreateButton = createButton

function AC.SetMinimapShown(show)
	db.minimap.hide = not show
	if button then if db.minimap.hide then button:Hide() else button:Show() end end
end

---------------------------------------------------------------------------
-- Settings: scale and position
---------------------------------------------------------------------------

function AC.SetScale(v)
	v = tonumber(v)
	if not v then return nil end
	if v > 3 then v = v / 100 end -- "/acook scale 90" means 90%
	v = math.max(SCALE_MIN, math.min(SCALE_MAX, floor(v * 100 + 0.5) / 100))
	db.scale = v
	if frame then frame:SetScale(v) end
	return v
end

function AC.ResetPosition()
	db.pos = nil
	db.scale = 1
	AC.ApplyLayout()
	out("Window moved back to the middle of the screen at 100%% size.")
end

---------------------------------------------------------------------------
-- Settings page: Esc > Options > AddOns > Alchemist's Cookbook  (/acook options)
-- Same approach as Grey Dump 1.0.2: a canvas-layout category through the
-- Settings API, InterfaceOptions_AddCategory only as a fallback.
---------------------------------------------------------------------------

local panel, category, pui

local function buildPanel()
	local p = CreateFrame("Frame", "AlchemistsCookbookOptionsPanel")
	p:Hide()
	pui = {}
	AC._pui = pui -- tests
	local L = 16
	local title = label(p, "GameFontNormalLarge", AC.NAME)
	title:SetPoint("TOPLEFT", p, "TOPLEFT", L, -16)
	local ver = label(p, "GameFontHighlightSmall", "v" .. AC.VERSION)
	ver:SetPoint("LEFT", title, "RIGHT", 8, 0)
	local sub = label(p, "GameFontHighlightSmall",
		"Browse your professions' recipes without opening the profession window, so a repeat craft keeps going. "
		.. "Open each profession once the normal way so the Cookbook can save it.", 560)
	sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)

	local open = pushButton(p, "Open Cookbook", 140, function() AC.Show() end)
	open:SetPoint("TOPLEFT", sub, "BOTTOMLEFT", 0, -16)
	pui.open = open

	local cb = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
	cb:SetSize(26, 26)
	cb:SetPoint("TOPLEFT", open, "BOTTOMLEFT", -2, -14)
	local cbl = label(cb, "GameFontHighlight", "Show minimap button")
	cbl:SetPoint("LEFT", cb, "RIGHT", 2, 1)
	cb:SetScript("OnClick", function(self) AC.SetMinimapShown(self:GetChecked() and true or false) AC.RefreshPanel() end)
	pui.minimap = cb

	local fl = label(p, "GameFontNormal", "Recipe filters (also at the top right of the Cookbook window):")
	fl:SetPoint("TOPLEFT", cb, "BOTTOMLEFT", 2, -14)
	local last = fl
	local function filterCheck(key, text, indent)
		local f = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
		f:SetSize(26, 26)
		f:SetPoint("TOPLEFT", last, "BOTTOMLEFT", (last == fl and -2 or 0) + (indent or 0), last == fl and -6 or -2)
		local fsl = label(f, "GameFontHighlight", text)
		fsl:SetPoint("LEFT", f, "RIGHT", 2, 1)
		f:SetScript("OnClick", function(self) AC.SetFilter(key, self:GetChecked() and true or false) end)
		last = f
		return f
	end
	pui.fSkill = filterCheck("skillup", "Skill-ups only: hide grey recipes that can't raise your skill")
	pui.fHave = filterCheck("have", "Have materials: only recipes you can make right now")
	pui.fBank = filterCheck("haveBank", "Count your bank too (for Have materials)", 20)

	local sl = label(p, "GameFontHighlight", "Window size:")
	sl:SetPoint("TOPLEFT", pui.fBank, "BOTTOMLEFT", -16, -16)
	pui.sizeLabel = sl
	local minus = pushButton(p, "-", 26, function() AC.SetScale((db.scale or 1) - SCALE_STEP) AC.RefreshPanel() end)
	minus:SetPoint("LEFT", sl, "RIGHT", 10, 0)
	local val = label(p, "GameFontHighlight", "", 50)
	val:SetPoint("LEFT", minus, "RIGHT", 8, 0)
	val:SetJustifyH("CENTER")
	local plus = pushButton(p, "+", 26, function() AC.SetScale((db.scale or 1) + SCALE_STEP) AC.RefreshPanel() end)
	plus:SetPoint("LEFT", val, "RIGHT", 8, 0)
	pui.minus, pui.plus, pui.scale = minus, plus, val

	local reset = pushButton(p, "Reset window position", 180, function() AC.ResetPosition() AC.RefreshPanel() end)
	reset:SetPoint("TOPLEFT", sl, "BOTTOMLEFT", -4, -16)
	pui.reset = reset

	-- Optional add-ons: one switch each, greyed out with "not installed" when the add-on isn't loaded.
	local il = label(p, "GameFontNormal", "Works with other add-ons (optional):")
	il:SetPoint("TOPLEFT", reset, "BOTTOMLEFT", 4, -18)
	local lastInteg = il
	pui.integ = {}
	local function integrationCheck(key, text)
		local f = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
		f:SetSize(26, 26)
		f:SetPoint("TOPLEFT", lastInteg, "BOTTOMLEFT", lastInteg == il and -2 or 0, lastInteg == il and -6 or -2)
		local fsl = label(f, "GameFontHighlight", text)
		fsl:SetPoint("LEFT", f, "RIGHT", 2, 1)
		local status = label(f, "GameFontDisableSmall", "")
		status:SetPoint("LEFT", fsl, "RIGHT", 8, 0)
		f.status = status
		f:SetScript("OnClick", function(self) AC.SetIntegration(key, self:GetChecked() and true or false) end)
		pui.integ[key] = f
		lastInteg = f
		return f
	end
	integrationCheck("itemtree", "Item Tree: tree button, item clicks and key on Cookbook items")
	integrationCheck("korwin", "Korwin Economy: cost, profit and disenchant value")

	local saved = label(p, "GameFontHighlightSmall", "", 560)
	saved:SetPoint("TOPLEFT", lastInteg, "BOTTOMLEFT", 4, -14)
	pui.saved = saved

	local note = label(p, "GameFontDisableSmall",
		"Keybind: Esc > Options > Keybindings > AddOns > Alchemist's Cookbook. Commands: /acook help", 560)
	note:SetPoint("TOPLEFT", saved, "BOTTOMLEFT", 0, -14)

	p:SetScript("OnShow", function() AC.RefreshPanel() end)
	return p
end

function AC.RefreshPanel()
	if not (pui and db) then return end
	pui.minimap:SetChecked(not db.minimap.hide)
	pui.fSkill:SetChecked(db.filters.skillup)
	pui.fHave:SetChecked(db.filters.have)
	pui.fBank:SetChecked(db.filters.haveBank)
	-- "Count your bank too" is hidden until Have materials is ticked (its value is kept);
	-- the rows below move up into its place while it's hidden.
	pui.sizeLabel:ClearAllPoints()
	if db.filters.have then
		pui.fBank:Show()
		pui.sizeLabel:SetPoint("TOPLEFT", pui.fBank, "BOTTOMLEFT", -16, -16)
	else
		pui.fBank:Hide()
		pui.sizeLabel:SetPoint("TOPLEFT", pui.fHave, "BOTTOMLEFT", 4, -16)
	end
	for key, f in pairs(pui.integ or {}) do
		local installed = AC.IntegrationInstalled(key)
		f:SetChecked(db.integrations[key] ~= false)
		if installed then f:Enable() f.status:SetText("") else f:Disable() f.status:SetText("(not installed)") end
	end
	pui.scale:SetText(format("%d%%", floor((db.scale or 1) * 100 + 0.5)))
	if (db.scale or 1) <= SCALE_MIN + 0.001 then pui.minus:Disable() else pui.minus:Enable() end
	if (db.scale or 1) >= SCALE_MAX - 0.001 then pui.plus:Disable() else pui.plus:Enable() end
	local lines = {}
	for _, n in ipairs(AC.ProfessionNames()) do
		local pr = cdb.professions[n]
		lines[#lines + 1] = format("%s (%d recipes, %d/%d)", n, #pr.recipes, pr.rank or 0, pr.maxRank or 0)
	end
	pui.saved:SetText("Saved on this character: " .. (#lines > 0 and table.concat(lines, ", ") or "nothing yet"))
end

function AC.RegisterPanel()
	if panel or not CreateFrame then return category end
	panel = buildPanel()
	panel.name = AC.NAME
	panel.OnCommit = function() end
	panel.OnDefault = function()
		AC.SetMinimapShown(true)
		AC.SetFilter("skillup", false) AC.SetFilter("have", false) AC.SetFilter("haveBank", false)
		AC.SetIntegration("itemtree", true) AC.SetIntegration("korwin", true)
		AC.ResetPosition()
	end
	panel.OnRefresh = function() AC.RefreshPanel() end
	panel.okay, panel.default, panel.refresh = panel.OnCommit, panel.OnDefault, panel.OnRefresh
	AC.panel = panel
	if Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory then
		local ok, cat = pcall(Settings.RegisterCanvasLayoutCategory, panel, panel.name)
		if ok and cat then
			pcall(Settings.RegisterAddOnCategory, cat)
			category = cat
			AC.panelAPI = "Settings"
		end
	end
	if not category and InterfaceOptions_AddCategory then
		InterfaceOptions_AddCategory(panel)
		AC.panelAPI = "InterfaceOptions"
	end
	AC.category = category
	return category
end

function AC.OpenOptions()
	if not db then return false end
	if not panel then AC.RegisterPanel() end
	if inCombat() then
		out("The settings page can't open in combat. Try again after the fight (or Esc > Options > AddOns > Alchemist's Cookbook).")
		return false
	end
	if category and Settings and Settings.OpenToCategory then
		local id = (category.GetID and category:GetID()) or category.ID
		if pcall(Settings.OpenToCategory, id) then return true end
	end
	if InterfaceOptionsFrame_OpenToCategory and panel then
		InterfaceOptionsFrame_OpenToCategory(panel)
		InterfaceOptionsFrame_OpenToCategory(panel)
		return true
	end
	out("Couldn't open the settings page. Find it under Esc > Options > AddOns > Alchemist's Cookbook.")
	return false
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

local function help()
	out("v%s. Commands (/acook or /cookbook):", AC.VERSION)
	out("  /acook  - open or close the Cookbook")
	out("  /acook <profession>  - open it on that profession, e.g. /acook black")
	out("  /acook list  - professions saved on this character")
	out("  /acook options  - settings page (minimap button, size, position, other add-ons)")
	out("  /acook skillup [on|off]  - only recipes that can still give a skill-up")
	out("  /acook have [on|off]  - only recipes you have materials for")
	out("  /acook bank [on|off]  - let \"have\" count your bank too")
	out("  /acook itemtree [on|off]  - Item Tree: tree button, item clicks and key on Cookbook items")
	out("  /acook korwin [on|off]  - Korwin Economy: cost, profit and disenchant value in the Cookbook")
	out("  /acook minimap  - show or hide the minimap button")
	out("  /acook scale <60-150>  - window size in percent")
	out("  /acook reset  - move the window back to the middle")
	out("  /acook forget <profession>  - delete that saved list")
	out("Open each profession once the normal way so it gets saved. Keybind: Game > Keybindings > AddOns > Alchemist's Cookbook.")
end

local function findProf(text)
	text = (text or ""):lower()
	if text == "" then return nil end
	for _, n in ipairs(AC.ProfessionNames()) do if n:lower() == text then return n end end
	for _, n in ipairs(AC.ProfessionNames()) do if n:lower():find(text, 1, true) == 1 then return n end end
end

function AC.Slash(msg)
	msg = msg or ""
	local cmd, rest = msg:match("^%s*(%S*)%s*(.-)%s*$")
	cmd = (cmd or ""):lower()
	if cmd == "" or cmd == "toggle" then
		AC.Toggle()
	elseif cmd == "help" or cmd == "?" then
		help()
	elseif cmd == "show" or cmd == "open" then
		AC.Show(rest ~= "" and rest or nil)
	elseif cmd == "hide" or cmd == "close" then
		AC.Hide()
	elseif cmd == "options" or cmd == "config" or cmd == "settings" then
		AC.OpenOptions()
	elseif cmd == "skillup" or cmd == "skillups" or cmd == "have" or cmd == "mats" or cmd == "bank" then
		local key = (cmd == "skillup" or cmd == "skillups") and "skillup" or (cmd == "bank" and "haveBank" or "have")
		local arg = (rest or ""):lower()
		local v = AC.SetFilter(key, arg == "on" and true or (arg == "off" and false or nil))
		out("%s %s.", AC.FILTERS[key], v and "|cff20ff20on|r" or "|cffff4040off|r")
		if key == "haveBank" and v and not db.filters.have then out("(Turn on Have materials with /acook have to use it.)") end
	elseif cmd == "itemtree" or cmd == "tree" or cmd == "korwin" or cmd == "economy" then
		local key = (cmd == "itemtree" or cmd == "tree") and "itemtree" or "korwin"
		local arg = (rest or ""):lower()
		local v = AC.SetIntegration(key, arg == "on" and true or (arg == "off" and false or nil))
		out("%s %s.%s", AC.INTEGRATION_NAMES[key], v and "|cff20ff20on|r" or "|cffff4040off|r",
			AC.IntegrationInstalled(key) and "" or " (It isn't installed, so nothing changes yet.)")
	elseif cmd == "minimap" then
		AC.SetMinimapShown(db.minimap.hide)
		out("Minimap button %s.", db.minimap.hide and "hidden" or "shown")
	elseif cmd == "scale" or cmd == "size" then
		local v = AC.SetScale(rest)
		if v then out("Window size set to %d%%.", floor(v * 100 + 0.5)) else out("Use /acook scale 60 to 150 (percent).") end
	elseif cmd == "reset" then
		AC.ResetPosition()
	elseif cmd == "list" then
		local names = AC.ProfessionNames()
		if #names == 0 then out("Nothing saved yet. Open each profession once and it will be saved.") end
		for _, n in ipairs(names) do
			local p = cdb.professions[n]
			out("  %s: %d recipes, skill %d/%d", n, #p.recipes, p.rank or 0, p.maxRank or 0)
		end
	elseif cmd == "forget" then
		local n = findProf(rest)
		if not n then out("No saved profession called %q. /acook list shows them.", rest) return end
		cdb.professions[n] = nil
		cdb.collapsed[n] = nil
		if selectedProf == n then selectedProf, selectedRecipe = nil, nil end
		out("Forgot %s. Open it again to re-save it.", n)
		AC.Refresh()
	elseif findProf(cmd .. (rest ~= "" and (" " .. rest) or "")) then
		AC.Show(findProf(cmd .. (rest ~= "" and (" " .. rest) or "")))
	else
		out("Unknown command %q.", cmd)
		help()
	end
	if AC.RefreshPanel then AC.RefreshPanel() end
end

SLASH_ALCHEMISTSCOOKBOOK1 = "/acook"
SLASH_ALCHEMISTSCOOKBOOK2 = "/cookbook"
if SlashCmdList then SlashCmdList.ALCHEMISTSCOOKBOOK = function(msg) AC.Slash(msg) end end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local TRADE_EVENTS = {
	TRADE_SKILL_SHOW = true, TRADE_SKILL_DATA_SOURCE_CHANGED = true,
	TRADE_SKILL_LIST_UPDATE = false, TRADE_SKILL_UPDATE = false, NEW_RECIPE_LEARNED = false,
}
local CRAFT_EVENTS = { CRAFT_SHOW = true, CRAFT_UPDATE = false }
local CAST_EVENTS = { "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_INTERRUPTED", "UNIT_SPELLCAST_FAILED" }
local CHAT_EVENTS = { "CHAT_MSG_LOOT", "CHAT_MSG_TRADESKILLS" }

if CreateFrame then
	local ev = CreateFrame("Frame")
	AC._ev = ev
	ev:RegisterEvent("ADDON_LOADED")
	ev:RegisterEvent("PLAYER_LOGIN")
	-- Some of these only exist on some clients; registering an unknown event errors, so pcall.
	for e in pairs(TRADE_EVENTS) do pcall(ev.RegisterEvent, ev, e) end
	for e in pairs(CRAFT_EVENTS) do pcall(ev.RegisterEvent, ev, e) end
	for _, e in ipairs(CAST_EVENTS) do
		if ev.RegisterUnitEvent then pcall(ev.RegisterUnitEvent, ev, e, "player") else pcall(ev.RegisterEvent, ev, e) end
	end
	for _, e in ipairs(CHAT_EVENTS) do pcall(ev.RegisterEvent, ev, e) end
	ev:SetScript("OnEvent", function(_, event, a1, a2, a3)
		if event == "ADDON_LOADED" and a1 == addonName then
			AlchemistsCookbookDB, AlchemistsCookbookCharDB = AC.InitDB(AlchemistsCookbookDB, AlchemistsCookbookCharDB)
			AC.RegisterPanel()
		elseif event == "PLAYER_LOGIN" then
			if not db then AlchemistsCookbookDB, AlchemistsCookbookCharDB = AC.InitDB(AlchemistsCookbookDB, AlchemistsCookbookCharDB) end
			createButton()
			AC.RegisterPanel()
			if (AC.purgedOnLoad or 0) > 0 then
				out("Removed %d saved list%s with no profession name (shown as \"Unknown\"). Open that profession again to re-save it.",
					AC.purgedOnLoad, AC.purgedOnLoad == 1 and "" or "s")
				AC.purgedOnLoad = 0
			end
		elseif not db then
			return
		elseif TRADE_EVENTS[event] ~= nil then
			AC.RequestScan("trade", TRADE_EVENTS[event])
		elseif CRAFT_EVENTS[event] ~= nil then
			AC.RequestScan("craft", CRAFT_EVENTS[event])
		elseif event:find("^UNIT_SPELLCAST_") then
			AC.OnCastEvent(event, a1, a2, a3)
		elseif event == "CHAT_MSG_LOOT" or event == "CHAT_MSG_TRADESKILLS" then
			AC.OnChatCreate(a1)
		end
	end)
end
