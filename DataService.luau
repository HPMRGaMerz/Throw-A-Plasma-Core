--!strict
--[[
	DataService
	Server-authoritative leaderstats and DataStore persistence for Throw a Core Plasma.

	Responsibilities:
	  - Create leaderstats: Credits (0), Charge (10), BestAltitude (0)
	  - Own the player attribute CapacitorTierIndex (1 = Starter Cell, up to 8)
	  - Load one profile per player, keyed by UserId
	  - Guard every DataStore request with pcall and retry transient save failures
	  - Claim a session lease so two servers never overwrite each other's snapshot
	  - Save on PlayerRemoving, BindToClose, and every AUTOSAVE_INTERVAL seconds

	Failure policy:
	  - If a profile cannot be loaded, the player keeps default leaderstats for the
	    session (DataLoaded = false) and nothing is saved, so defaults never wipe
	    real data.
]]

local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Modules = ReplicatedStorage:WaitForChild("Modules")
local GameConfig = require(Modules:WaitForChild("GameConfig")) :: any
local capacitorTiers: { any } = GameConfig.CapacitorTiers :: any
local MAX_CAPACITOR_TIER: number = #capacitorTiers

local STORE_NAME = "PlayerData"
local KEY_PREFIX = "Player_"
local SCHEMA_VERSION = 2 -- v2 adds CapacitorTierIndex; v1 records load with the default (1)
local SESSION_ID = HttpService:GenerateGUID(false)
local LEASE_SECONDS = 300
local CLAIM_ATTEMPTS = 3
local SAVE_ATTEMPTS = 3
local AUTOSAVE_INTERVAL = 120

type PlayerData = {
	Credits: number,
	Charge: number,
	BestAltitude: number,
	CapacitorTierIndex: number,
}

type Profile = {
	loaded: boolean,
	saving: boolean,
	finalized: boolean,
}

local DEFAULT_DATA: PlayerData = {
	Credits = 0,
	Charge = 10,
	BestAltitude = 0,
	CapacitorTierIndex = 1,
}

local store = DataStoreService:GetDataStore(STORE_NAME)
local profiles: { [Player]: Profile } = {}

local function keyFor(player: Player): string
	return KEY_PREFIX .. tostring(player.UserId)
end

local function toCount(value: unknown, fallback: number): number
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		return fallback
	end
	return math.max(0, math.floor(value))
end

local function toTierIndex(value: unknown, fallback: number): number
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		return fallback
	end
	return math.clamp(math.floor(value), 1, MAX_CAPACITOR_TIER)
end

local function sanitizeData(raw: unknown): PlayerData
	if type(raw) ~= "table" then
		return {
			Credits = DEFAULT_DATA.Credits,
			Charge = DEFAULT_DATA.Charge,
			BestAltitude = DEFAULT_DATA.BestAltitude,
			CapacitorTierIndex = DEFAULT_DATA.CapacitorTierIndex,
		}
	end

	local record: any = raw
	return {
		Credits = toCount(record.Credits, DEFAULT_DATA.Credits),
		Charge = toCount(record.Charge, DEFAULT_DATA.Charge),
		BestAltitude = toCount(record.BestAltitude, DEFAULT_DATA.BestAltitude),
		CapacitorTierIndex = toTierIndex(record.CapacitorTierIndex, DEFAULT_DATA.CapacitorTierIndex),
	}
end

local function getTierIndex(player: Player): number
	return toTierIndex(player:GetAttribute("CapacitorTierIndex"), DEFAULT_DATA.CapacitorTierIndex)
end

local function createLeaderstats(player: Player)
	local leaderstats = Instance.new("Folder")
	leaderstats.Name = "leaderstats"

	local credits = Instance.new("IntValue")
	credits.Name = "Credits"
	credits.Value = DEFAULT_DATA.Credits
	credits.Parent = leaderstats

	local charge = Instance.new("IntValue")
	charge.Name = "Charge"
	charge.Value = DEFAULT_DATA.Charge
	charge.Parent = leaderstats

	local bestAltitude = Instance.new("IntValue")
	bestAltitude.Name = "BestAltitude"
	bestAltitude.Value = DEFAULT_DATA.BestAltitude
	bestAltitude.Parent = leaderstats

	-- ShopService follows this attribute to keep the player's Capacitor tool in sync.
	player:SetAttribute("CapacitorTierIndex", DEFAULT_DATA.CapacitorTierIndex)
	leaderstats.Parent = player
end

local function getStat(player: Player, name: string): IntValue?
	local leaderstats = player:FindFirstChild("leaderstats")
	if not leaderstats then
		return nil
	end
	local stat = leaderstats:FindFirstChild(name)
	if stat and stat:IsA("IntValue") then
		return stat
	end
	return nil
end

local function applyData(player: Player, data: PlayerData)
	local credits = getStat(player, "Credits")
	if credits then
		credits.Value = data.Credits
	end

	local charge = getStat(player, "Charge")
	if charge then
		charge.Value = data.Charge
	end

	local bestAltitude = getStat(player, "BestAltitude")
	if bestAltitude then
		bestAltitude.Value = data.BestAltitude
	end

	-- Fires after CapacitorTierIndex is applied so ShopService swaps in the unlocked tool.
	player:SetAttribute("CapacitorTierIndex", data.CapacitorTierIndex)
end

local function snapshot(player: Player): PlayerData
	local credits = getStat(player, "Credits")
	local charge = getStat(player, "Charge")
	local bestAltitude = getStat(player, "BestAltitude")
	return {
		Credits = if credits then math.floor(credits.Value) else DEFAULT_DATA.Credits,
		Charge = if charge then math.floor(charge.Value) else DEFAULT_DATA.Charge,
		BestAltitude = if bestAltitude then math.floor(bestAltitude.Value) else DEFAULT_DATA.BestAltitude,
		CapacitorTierIndex = getTierIndex(player),
	}
end

-- Attempts to atomically stamp the key with this server's session lease and read its data.
-- Returns (false, nil) when the request fails or another live session holds the lease.
local function tryClaimSession(player: Player): (boolean, PlayerData?)
	local key = keyFor(player)
	local claimed = false
	local loadedData: PlayerData? = nil

	local ok, err = pcall(function()
		store:UpdateAsync(key, function(record: any)
			claimed = false
			loadedData = nil

			local entry: { [string]: any }
			if type(record) == "table" then
				entry = record
			else
				entry = {}
			end
			local lock = entry.lock
			local now = os.time()

			if
				type(lock) == "table"
				and lock.owner ~= SESSION_ID
				and type(lock.at) == "number"
				and now - lock.at < LEASE_SECONDS
			then
				return nil -- Another live session owns this profile; cancel the write.
			end

			local data = sanitizeData(entry.data)
			entry.schema = SCHEMA_VERSION
			entry.data = data
			entry.lock = { owner = SESSION_ID, at = now }

			claimed = true
			loadedData = data
			return entry
		end)
	end)

	if not ok then
		warn(`[DataService] Claim request failed for {player.Name} ({key}): {err}`)
		return false, nil
	end
	if not claimed then
		warn(`[DataService] Profile for {player.Name} ({key}) is locked by another live session`)
		return false, nil
	end

	local data = loadedData
	if data == nil then
		return false, nil
	end
	return true, data
end

local function claimSession(player: Player): (boolean, PlayerData?)
	for attempt = 1, CLAIM_ATTEMPTS do
		local claimed, data = tryClaimSession(player)
		if claimed then
			return true, data
		end

		local profile = profiles[player]
		if not profile or profile.finalized then
			break
		end
		if attempt < CLAIM_ATTEMPTS then
			task.wait(attempt + math.random() * 0.5)
		end
	end
	return false, nil
end

-- Writes a full snapshot with UpdateAsync. When release is true the session lease is removed.
-- Returns true only when this session owned the key and the write was accepted.
local function writeProfile(player: Player, data: PlayerData, release: boolean): boolean
	local key = keyFor(player)

	for attempt = 1, SAVE_ATTEMPTS do
		local owned = false
		local ok, err = pcall(function()
			store:UpdateAsync(key, function(record: any)
				owned = false
				if type(record) ~= "table" or type(record.lock) ~= "table" or record.lock.owner ~= SESSION_ID then
					return nil -- Lost ownership: never overwrite a newer session's data.
				end

				record.schema = SCHEMA_VERSION
				record.data = data
				record.lock = if release then nil else { owner = SESSION_ID, at = os.time() }
				owned = true
				return record
			end)
		end)

		if ok and owned then
			return true
		end
		if ok and not owned then
			warn(`[DataService] Lost session ownership for {player.Name} ({key}); save cancelled`)
			return false
		end

		warn(`[DataService] Save attempt {attempt}/{SAVE_ATTEMPTS} failed for {player.Name} ({key}): {err}`)
		if attempt < SAVE_ATTEMPTS then
			task.wait(2 ^ attempt + math.random())
		end
	end

	return false
end

-- Saves a player's profile. release = true performs the final save and waits for any
-- in-flight autosave so the lease is released last.
local function savePlayer(player: Player, release: boolean)
	local profile = profiles[player]
	if not profile then
		return
	end

	if profile.finalized then
		-- A final save is already running (for example PlayerRemoving during shutdown).
		while profile.saving do
			task.wait(0.1)
		end
		return
	end

	if release then
		profile.finalized = true
		while profile.saving do
			task.wait(0.1)
		end
	elseif profile.saving then
		return
	end

	if not profile.loaded then
		return
	end

	profile.saving = true
	writeProfile(player, snapshot(player), release)
	if release then
		profile.loaded = false
	end
	profile.saving = false
end

local function loadPlayer(player: Player)
	local profile = profiles[player]
	if not profile then
		return
	end

	local claimed, data = claimSession(player)
	if not claimed then
		return -- Keep default leaderstats; DataLoaded stays false so nothing is saved.
	end
	if data == nil then
		return
	end

	applyData(player, data)
	profile.loaded = true

	if profile.finalized or profiles[player] ~= profile or not player:IsDescendantOf(Players) then
		-- The player left (or the server started shutting down) while the claim was in flight.
		profile.finalized = true
		profile.saving = true
		writeProfile(player, snapshot(player), true)
		profile.saving = false
		profile.loaded = false
		profiles[player] = nil
		return
	end

	player:SetAttribute("DataLoaded", true)
end

local function onPlayerAdded(player: Player)
	if profiles[player] then
		return
	end

	createLeaderstats(player)
	player:SetAttribute("DataLoaded", false)
	profiles[player] = {
		loaded = false,
		saving = false,
		finalized = false,
	}

	task.spawn(loadPlayer, player)
end

local function onPlayerRemoving(player: Player)
	savePlayer(player, true)
	profiles[player] = nil
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)

-- Cover players who joined before this script connected.
for _, player in Players:GetPlayers() do
	task.spawn(onPlayerAdded, player)
end

-- Periodic autosave so a server crash loses at most AUTOSAVE_INTERVAL seconds of progress.
task.spawn(function()
	while true do
		task.wait(AUTOSAVE_INTERVAL)
		for _, player in Players:GetPlayers() do
			if profiles[player] then
				savePlayer(player, false)
			end
		end
	end
end)

-- Flush every remaining player before the server closes (Roblox allows at most 30 seconds).
game:BindToClose(function()
	local remaining = 0
	for _, player in Players:GetPlayers() do
		remaining += 1
		task.spawn(function()
			savePlayer(player, true)
			remaining -= 1
		end)
	end

	local deadline = os.clock() + 25
	while remaining > 0 and os.clock() < deadline do
		task.wait(0.1)
	end
end)
