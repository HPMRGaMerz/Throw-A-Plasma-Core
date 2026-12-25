--!strict
--[[
	ChargeService
	Server-authoritative handler for ReplicatedStorage.Remotes.ChargeEvent.

	Flow:
	  Tool.Activated (client) -> ChargeEvent:FireServer()
	  -> equipped Tool name resolves to a CapacitorTier in GameConfig
	  -> per-player cooldown validation (claimed before anything can yield)
	  -> leaderstats.Charge += tier.ChargePerClick

	Adding future capacitor Tools only requires adding their tier to GameConfig
	and setting the Tool's Name to the tier's Name.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Modules = ReplicatedStorage:WaitForChild("Modules")
local GameConfig = require(Modules:WaitForChild("GameConfig")) :: any

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local chargeEventInstance = Remotes:WaitForChild("ChargeEvent")
if not chargeEventInstance:IsA("RemoteEvent") then
	error("ReplicatedStorage.Remotes.ChargeEvent must be a RemoteEvent")
end
local ChargeEvent = chargeEventInstance :: RemoteEvent

type ChargingTier = {
	Name: string,
	ChargePerClick: number,
	Cooldown: number,
}

local lastChargeAt: { [Player]: number } = {}

local function getTierForTool(tool: Tool): ChargingTier?
	local tier = GameConfig.GetCapacitorTierByName(tool.Name)
	if tier then
		return tier :: ChargingTier
	end
	return nil
end

local function getEquippedTool(player: Player): Tool?
	local character = player.Character
	if not character then
		return nil
	end
	local tool = character:FindFirstChildOfClass("Tool")
	if tool and tool:IsA("Tool") then
		return tool
	end
	return nil
end

local function getChargeValue(player: Player): IntValue?
	local leaderstats = player:FindFirstChild("leaderstats")
	if not leaderstats then
		return nil
	end
	local charge = leaderstats:FindFirstChild("Charge")
	if charge and charge:IsA("IntValue") then
		return charge
	end
	return nil
end

local function onChargeRequested(player: Player)
	local tool = getEquippedTool(player)
	if not tool then
		return
	end

	local tier = getTierForTool(tool)
	if not tier then
		return
	end

	local now = os.clock()
	local last = lastChargeAt[player]
	if last and now - last < tier.Cooldown then
		return
	end
	lastChargeAt[player] = now -- Claim the cooldown before any further work.

	local charge = getChargeValue(player)
	if not charge then
		return
	end

	charge.Value += tier.ChargePerClick
end

ChargeEvent.OnServerEvent:Connect(onChargeRequested)

Players.PlayerRemoving:Connect(function(player: Player)
	lastChargeAt[player] = nil
end)
