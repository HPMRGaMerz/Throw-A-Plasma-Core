--!strict
--[[
	ThrowService
	Server-authoritative handler for ReplicatedStorage.Remotes.ThrowEvent.

	Flow (client -> server -> client):
	  PlasmaHud Throw button -> ThrowEvent:FireServer() (no arguments)
	  -> validate player, payload, leaderstats and Charge > 0
	  -> claim the per-player throw cooldown (no yields anywhere in this handler)
	  -> consume all stored Charge
	  -> altitude = Charge * BaseAltitudePerCharge * tier.LuckMultiplier * zone.LuckMultiplier
	  -> grant Credits and raise BestAltitude when beaten
	  -> update replicated zone attributes and send a ThrowEvent result to the thrower

	Tier source: player attribute "CapacitorTierIndex" (default 1 = Starter Cell).
	The future shop/upgrade system only needs to set that attribute; invalid values
	fall back to tier 1.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Modules = ReplicatedStorage:WaitForChild("Modules")
local GameConfig = require(Modules:WaitForChild("GameConfig")) :: any

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local throwEventInstance = Remotes:WaitForChild("ThrowEvent")
if not throwEventInstance:IsA("RemoteEvent") then
	error("ReplicatedStorage.Remotes.ThrowEvent must be a RemoteEvent")
end
local ThrowEvent = throwEventInstance :: RemoteEvent

type ThrowTier = {
	Index: number,
	Name: string,
	LuckMultiplier: number,
}

type ZoneInfo = {
	Index: number,
	Id: string,
	Name: string,
	LuckMultiplier: number,
	SkyColor: Color3,
	TrailColor: Color3,
}

type ThrowSettings = {
	BaseAltitudePerCharge: number,
	Cooldown: number,
	CreditsPerMetre: number,
	MinCredits: number,
}

local ThrowSettings: ThrowSettings = GameConfig.Throw :: any
local Tiers: { ThrowTier } = GameConfig.CapacitorTiers :: any
local lastThrowAt: { [Player]: number } = {}

local function isActivePlayer(player: Player): boolean
	return player:IsA("Player") and Players:GetPlayerByUserId(player.UserId) == player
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

local function getTierForPlayer(player: Player): ThrowTier
	local rawIndex = player:GetAttribute("CapacitorTierIndex")
	local tierIndex = 1
	if type(rawIndex) == "number" and rawIndex == rawIndex and rawIndex >= 1 and rawIndex < math.huge then
		tierIndex = math.floor(rawIndex)
	end

	local tier: ThrowTier? = Tiers[tierIndex]
	if tier then
		return tier
	end
	return Tiers[1]
end

local function getZoneForAltitude(altitude: number): ZoneInfo
	return GameConfig.GetZoneForAltitude(altitude) :: ZoneInfo
end

-- Replicated zone metadata for future skybox/trail systems and the HUD.
local function publishZone(player: Player, zone: ZoneInfo)
	player:SetAttribute("ZoneId", zone.Id)
	player:SetAttribute("ZoneName", zone.Name)
	player:SetAttribute("ZoneIndex", zone.Index)
	player:SetAttribute("SkyColor", zone.SkyColor)
	player:SetAttribute("TrailColor", zone.TrailColor)
end

local function onThrowRequested(player: Player, ...: any)
	if select("#", ...) ~= 0 then
		return -- Malformed request: ThrowEvent takes no arguments.
	end
	if not isActivePlayer(player) then
		return
	end

	local charge = getStat(player, "Charge")
	local credits = getStat(player, "Credits")
	local bestAltitude = getStat(player, "BestAltitude")
	if not charge or not credits or not bestAltitude then
		return
	end

	local chargeSpent = charge.Value
	if chargeSpent <= 0 then
		return
	end

	local now = os.clock()
	local lastThrow = lastThrowAt[player]
	if lastThrow and now - lastThrow < ThrowSettings.Cooldown then
		return -- Still on cooldown; reject spam without consuming cooldown or state.
	end
	lastThrowAt[player] = now -- Claim the cooldown before mutating anything.

	-- Zone luck comes from the zone the player has already reached; tier luck comes from
	-- the Capacitor tier attribute. Both multiply into the throw altitude.
	local tier = getTierForPlayer(player)
	local zone = getZoneForAltitude(bestAltitude.Value)
	local altitude = math.max(
		1,
		math.floor(chargeSpent * ThrowSettings.BaseAltitudePerCharge * tier.LuckMultiplier * zone.LuckMultiplier + 0.5)
	)
	local creditsEarned = math.max(ThrowSettings.MinCredits, math.floor(altitude * ThrowSettings.CreditsPerMetre))

	charge.Value = 0
	credits.Value += creditsEarned

	local newRecord = altitude > bestAltitude.Value
	if newRecord then
		bestAltitude.Value = altitude
	end

	local activeZone = getZoneForAltitude(bestAltitude.Value)
	publishZone(player, activeZone)

	ThrowEvent:FireClient(player, {
		ChargeSpent = chargeSpent,
		Altitude = altitude,
		CreditsEarned = creditsEarned,
		BestAltitude = bestAltitude.Value,
		NewRecord = newRecord,
		ZoneId = activeZone.Id,
		ZoneName = activeZone.Name,
		ZoneIndex = activeZone.Index,
		SkyColor = activeZone.SkyColor,
		TrailColor = activeZone.TrailColor,
		TierName = tier.Name,
		TierIndex = tier.Index,
	})
end

ThrowEvent.OnServerEvent:Connect(onThrowRequested)

local function initializePlayer(player: Player)
	local leaderstats = player:WaitForChild("leaderstats", 10)
	if not leaderstats or not player:IsDescendantOf(Players) then
		return
	end

	local bestAltitude = leaderstats:FindFirstChild("BestAltitude")
	if bestAltitude and bestAltitude:IsA("IntValue") then
		publishZone(player, getZoneForAltitude(bestAltitude.Value))
		-- DataService may apply a saved BestAltitude after this runs; keep zone attributes in sync.
		bestAltitude:GetPropertyChangedSignal("Value"):Connect(function()
			if player:IsDescendantOf(Players) then
				publishZone(player, getZoneForAltitude(bestAltitude.Value))
			end
		end)
	else
		publishZone(player, getZoneForAltitude(0))
	end
end

local function onPlayerAdded(player: Player)
	lastThrowAt[player] = nil
	task.spawn(initializePlayer, player)
end

Players.PlayerAdded:Connect(onPlayerAdded)
for _, player in Players:GetPlayers() do
	task.spawn(onPlayerAdded, player)
end

Players.PlayerRemoving:Connect(function(player: Player)
	lastThrowAt[player] = nil
end)
