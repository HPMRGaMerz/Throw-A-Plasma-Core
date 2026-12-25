--!strict
--[[
	GameConfig
	Shared, read-only tuning for Throw a Core Plasma.

	CapacitorTiers      - 8 exponential charge tiers (Starter Cell -> Dimension Splicer)
	CosmicAltitudeZones - 7 altitude bands ordered by MinAltitude, with visual metadata
	Throw               - base numbers for converting stored Charge into altitude and Credits

	Keep per-player state out of this module; it is required on both server and client.
]]

export type CapacitorTier = {
	Index: number,
	Id: string,
	Name: string,
	ChargePerClick: number,
	Cooldown: number, -- seconds between successful charges
	Cost: number, -- Credits required to unlock (0 = owned from the start)
	LuckMultiplier: number, -- scales throw altitude together with the active zone's LuckMultiplier
}

export type CosmicAltitudeZone = {
	Index: number,
	Id: string,
	Name: string,
	MinAltitude: number, -- metres; the zone lasts until the next zone's MinAltitude
	LuckMultiplier: number,
	SkyColor: Color3,
	TrailColor: Color3,
}

export type ThrowConfig = {
	BaseAltitudePerCharge: number, -- metres per Charge at 1x tier luck and 1x zone luck
	Cooldown: number, -- seconds between accepted throws
	CreditsPerMetre: number, -- Credits earned per metre of throw altitude
	MinCredits: number, -- floor for Credits earned from an accepted throw
}

local CapacitorTiers: { CapacitorTier } = {
	{
		Index = 1,
		Id = "starter_cell",
		Name = "Starter Cell",
		ChargePerClick = 1,
		Cooldown = 0.5,
		Cost = 0,
		LuckMultiplier = 1,
	},
	{
		Index = 2,
		Id = "ion_coil",
		Name = "Ion Coil",
		ChargePerClick = 3,
		Cooldown = 0.45,
		Cost = 100,
		LuckMultiplier = 1.25,
	},
	{
		Index = 3,
		Id = "arc_reactor",
		Name = "Arc Reactor",
		ChargePerClick = 10,
		Cooldown = 0.4,
		Cost = 1_200,
		LuckMultiplier = 1.6,
	},
	{
		Index = 4,
		Id = "fusion_core",
		Name = "Fusion Core",
		ChargePerClick = 35,
		Cooldown = 0.35,
		Cost = 15_000,
		LuckMultiplier = 2,
	},
	{
		Index = 5,
		Id = "neutron_rod",
		Name = "Neutron Rod",
		ChargePerClick = 120,
		Cooldown = 0.3,
		Cost = 180_000,
		LuckMultiplier = 2.5,
	},
	{
		Index = 6,
		Id = "antimatter_chamber",
		Name = "Antimatter Chamber",
		ChargePerClick = 450,
		Cooldown = 0.25,
		Cost = 2_500_000,
		LuckMultiplier = 3.2,
	},
	{
		Index = 7,
		Id = "singularity_core",
		Name = "Singularity Core",
		ChargePerClick = 1_800,
		Cooldown = 0.2,
		Cost = 40_000_000,
		LuckMultiplier = 4,
	},
	{
		Index = 8,
		Id = "dimension_splicer",
		Name = "Dimension Splicer",
		ChargePerClick = 8_000,
		Cooldown = 0.15,
		Cost = 750_000_000,
		LuckMultiplier = 5,
	},
}

local CosmicAltitudeZones: { CosmicAltitudeZone } = {
	{
		Index = 1,
		Id = "neon_atmosphere",
		Name = "Neon Atmosphere",
		MinAltitude = 0,
		LuckMultiplier = 1,
		SkyColor = Color3.fromRGB(10, 40, 70),
		TrailColor = Color3.fromRGB(0, 229, 255),
	},
	{
		Index = 2,
		Id = "stratosphere",
		Name = "Stratosphere",
		MinAltitude = 500,
		LuckMultiplier = 1.5,
		SkyColor = Color3.fromRGB(30, 90, 170),
		TrailColor = Color3.fromRGB(110, 205, 255),
	},
	{
		Index = 3,
		Id = "low_orbit",
		Name = "Low Orbit",
		MinAltitude = 2_500,
		LuckMultiplier = 2.25,
		SkyColor = Color3.fromRGB(5, 12, 34),
		TrailColor = Color3.fromRGB(180, 220, 255),
	},
	{
		Index = 4,
		Id = "solar_system",
		Name = "Solar System",
		MinAltitude = 15_000,
		LuckMultiplier = 3.5,
		SkyColor = Color3.fromRGB(28, 12, 64),
		TrailColor = Color3.fromRGB(255, 176, 64),
	},
	{
		Index = 5,
		Id = "deep_galaxy",
		Name = "Deep Galaxy",
		MinAltitude = 100_000,
		LuckMultiplier = 5.5,
		SkyColor = Color3.fromRGB(48, 14, 82),
		TrailColor = Color3.fromRGB(255, 80, 230),
	},
	{
		Index = 6,
		Id = "void_rift",
		Name = "Void Rift",
		MinAltitude = 750_000,
		LuckMultiplier = 9,
		SkyColor = Color3.fromRGB(12, 3, 22),
		TrailColor = Color3.fromRGB(150, 90, 255),
	},
	{
		Index = 7,
		Id = "quantum_dimension",
		Name = "Quantum Dimension",
		MinAltitude = 5_000_000,
		LuckMultiplier = 15,
		SkyColor = Color3.fromRGB(4, 28, 34),
		TrailColor = Color3.fromRGB(60, 255, 200),
	},
}

local Throw: ThrowConfig = {
	BaseAltitudePerCharge = 25,
	Cooldown = 1.5,
	CreditsPerMetre = 0.2,
	MinCredits = 1,
}

for _, tier in CapacitorTiers do
	table.freeze(tier)
end
for _, zone in CosmicAltitudeZones do
	table.freeze(zone)
end
table.freeze(CapacitorTiers)
table.freeze(CosmicAltitudeZones)
table.freeze(Throw)

-- Returns the tier at a 1-based index, or nil when the index is out of range.
local function getCapacitorTier(index: number): CapacitorTier?
	return CapacitorTiers[index]
end

-- Returns the tier whose Name matches the given Tool name, or nil if unknown.
local function getCapacitorTierByName(name: string): CapacitorTier?
	for _, tier in CapacitorTiers do
		if tier.Name == name then
			return tier
		end
	end
	return nil
end

-- Returns the highest zone whose MinAltitude the altitude has reached.
local function getZoneForAltitude(altitude: number): CosmicAltitudeZone
	local zone = CosmicAltitudeZones[1]
	for index = 2, #CosmicAltitudeZones do
		local candidate = CosmicAltitudeZones[index]
		if altitude < candidate.MinAltitude then
			break
		end
		zone = candidate
	end
	return zone
end

return table.freeze({
	CapacitorTiers = CapacitorTiers,
	CosmicAltitudeZones = CosmicAltitudeZones,
	Throw = Throw,
	GetCapacitorTier = getCapacitorTier,
	GetCapacitorTierByName = getCapacitorTierByName,
	GetZoneForAltitude = getZoneForAltitude,
})
