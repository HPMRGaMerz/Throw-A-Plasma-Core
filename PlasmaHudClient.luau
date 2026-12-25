--!strict
--[[
	PlasmaHudClient (LocalScript inside StarterGui -> PlasmaHud)
	Launch Simulator style HUD: binds the authored glossy stat pills, slim zone
	banner, action rail, hero launch dock, toast, floating throw popups, and the
	centered Upgrade Shop modal to replicated leaderstats, the current Cosmic
	Altitude Zone, the Throw action and the Capacitor Upgrade shop.

	Client responsibilities:
	  - presentation and input only; ThrowService and ShopService stay authoritative
	  - mirrors GameConfig.Throw.Cooldown for launch button feedback
	  - Upgrade button disables whenever Credits < next tier Cost or at Max Tier
--]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local GuiService = game:GetService("GuiService")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer

local Modules = ReplicatedStorage:WaitForChild("Modules")
local GameConfig = require(Modules:WaitForChild("GameConfig")) :: any

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local throwEventInstance = Remotes:WaitForChild("ThrowEvent")
if not throwEventInstance:IsA("RemoteEvent") then
	error("ReplicatedStorage.Remotes.ThrowEvent must be a RemoteEvent")
end
local ThrowEvent = throwEventInstance :: RemoteEvent

local buyTierEventInstance = Remotes:WaitForChild("BuyTierEvent")
if not buyTierEventInstance:IsA("RemoteEvent") then
	error("ReplicatedStorage.Remotes.BuyTierEvent must be a RemoteEvent")
end
local BuyTierEvent = buyTierEventInstance :: RemoteEvent

type ZoneView = {
	Index: number,
	Id: string,
	Name: string,
	MinAltitude: number,
	LuckMultiplier: number,
	TrailColor: Color3,
	SkyColor: Color3,
}

type CapacitorTierView = {
	Index: number,
	Id: string,
	Name: string,
	ChargePerClick: number,
	Cooldown: number,
	Cost: number,
}

local Tiers: { CapacitorTierView } = GameConfig.CapacitorTiers :: any
local Zones: { ZoneView } = GameConfig.CosmicAltitudeZones :: any
local MAX_TIER = #Tiers
local THROW_COOLDOWN: number = GameConfig.Throw.Cooldown
local METER_FULL_CHARGE = 10

local COL_WHITE = Color3.fromRGB(255, 255, 255)
local COL_CYAN = Color3.fromRGB(0, 229, 255)
local COL_GOLD = Color3.fromRGB(255, 208, 86)
local COL_GREEN = Color3.fromRGB(69, 255, 117)
local COL_RED = Color3.fromRGB(255, 78, 92)

local GRAD_LAUNCH_READY = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(72, 236, 255)),
	ColorSequenceKeypoint.new(0.5, Color3.fromRGB(27, 157, 255)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(12, 95, 232)),
})
local GRAD_LAUNCH_COOLDOWN = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(104, 134, 168)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(46, 66, 98)),
})
local GRAD_LAUNCH_DISABLED = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(56, 70, 92)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(24, 34, 52)),
})
local GRAD_METER_NORMAL = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(108, 247, 255)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(27, 139, 255)),
})
local GRAD_METER_FULL = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 238, 140)),
	ColorSequenceKeypoint.new(0.55, Color3.fromRGB(120, 250, 255)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(40, 160, 255)),
})
local GRAD_UPGRADE_READY = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(132, 255, 152)),
	ColorSequenceKeypoint.new(0.45, Color3.fromRGB(48, 224, 108)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(16, 158, 74)),
})
local GRAD_UPGRADE_DISABLED = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(84, 100, 120)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(44, 56, 76)),
})
local GRAD_UPGRADE_MAX = ColorSequence.new({
	ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 236, 132)),
	ColorSequenceKeypoint.new(0.5, Color3.fromRGB(245, 190, 62)),
	ColorSequenceKeypoint.new(1, Color3.fromRGB(196, 128, 22)),
})

local F_TITLE = Font.fromEnum(Enum.Font.FredokaOne)

local function requireChild(parent: Instance, name: string, className: string): Instance
	local child = parent:WaitForChild(name)
	if not child:IsA(className) then
		error("PlasmaHud: " .. name .. " must be a " .. className)
	end
	return child
end

local function requireClass(parent: Instance, className: string): Instance
	local child = parent:FindFirstChildOfClass(className)
	if not child then
		error("PlasmaHud: missing " .. className .. " in " .. parent:GetFullName())
	end
	return child
end

local function ensureScale(parent: Instance, name: string): UIScale
	local existing = parent:FindFirstChild(name)
	if existing and existing:IsA("UIScale") then
		return existing
	end
	local created = Instance.new("UIScale")
	created.Name = name
	created.Scale = 1
	created.Parent = parent
	return created
end

local parentGui = script.Parent
if not parentGui or not parentGui:IsA("ScreenGui") then
	error("PlasmaHudClient must be a child of a ScreenGui")
end
local gui = parentGui :: ScreenGui
local hudRoot = requireChild(gui, "HudRoot", "Frame") :: Frame

-- ===== Widget bindings =====
local topLeft = requireChild(hudRoot, "TopLeftStats", "Frame") :: Frame
local topLeftList = requireClass(topLeft, "UIListLayout") :: UIListLayout

local chargePill = requireChild(topLeft, "ChargePill", "Frame") :: Frame
local chargeAura = requireChild(chargePill, "Aura", "Frame") :: Frame
local chargeAuraStroke = requireClass(chargeAura, "UIStroke") :: UIStroke
local chargeBadge = requireChild(chargePill, "IconBadge", "Frame") :: Frame
local chargeBadgeScale = requireChild(chargeBadge, "BadgePulse", "UIScale") :: UIScale
local chargeValue = requireChild(chargePill, "ChargeValue", "TextLabel") :: TextLabel
local chargeCaption = requireChild(chargePill, "ChargeCaption", "TextLabel") :: TextLabel
local chargeTierLabel = requireChild(chargePill, "ChargeTierLabel", "TextLabel") :: TextLabel
local chargePillPop = ensureScale(chargePill, "PillPop")

local creditsPill = requireChild(topLeft, "CreditsPill", "Frame") :: Frame
local creditsAura = requireChild(creditsPill, "Aura", "Frame") :: Frame
local creditsAuraStroke = requireClass(creditsAura, "UIStroke") :: UIStroke
local creditsBadge = requireChild(creditsPill, "IconBadge", "Frame") :: Frame
local creditsBadgeScale = requireChild(creditsBadge, "BadgePulse", "UIScale") :: UIScale
local creditsValue = requireChild(creditsPill, "CreditsValue", "TextLabel") :: TextLabel
local creditsCaption = requireChild(creditsPill, "CreditsCaption", "TextLabel") :: TextLabel
local creditsSubLabel = requireChild(creditsPill, "CreditsSubLabel", "TextLabel") :: TextLabel
local creditsPillPop = ensureScale(creditsPill, "PillPop")

local zoneBanner = requireChild(hudRoot, "ZoneBanner", "Frame") :: Frame
local zoneBannerStroke = requireClass(zoneBanner, "UIStroke") :: UIStroke
local bestLabel = requireChild(zoneBanner, "BestLabel", "TextLabel") :: TextLabel
local zoneNameLabel = requireChild(zoneBanner, "ZoneNameLabel", "TextLabel") :: TextLabel
local progressTrack = requireChild(zoneBanner, "ProgressTrack", "Frame") :: Frame
local progressFill = requireChild(progressTrack, "ProgressFill", "Frame") :: Frame
local progressFillGrad = requireClass(progressFill, "UIGradient") :: UIGradient

local rail = requireChild(hudRoot, "ActionRail", "Frame") :: Frame
local railList = requireClass(rail, "UIListLayout") :: UIListLayout
local shopButton = requireChild(rail, "ShopButton", "TextButton") :: TextButton
local shopFace = requireChild(shopButton, "Face", "Frame") :: Frame
local notifyDot = requireChild(shopFace, "NotifyDot", "Frame") :: Frame
local notifyDotStroke = requireClass(notifyDot, "UIStroke") :: UIStroke
local notifyPulse = requireChild(notifyDot, "DotPulse", "UIScale") :: UIScale
local helpButton = requireChild(rail, "HelpButton", "TextButton") :: TextButton
local helpFace = requireChild(helpButton, "Face", "Frame") :: Frame

local dock = requireChild(hudRoot, "LaunchDock", "Frame") :: Frame
local meterWrap = requireChild(dock, "MeterWrap", "Frame") :: Frame
local meterCaption = requireChild(meterWrap, "MeterCaption", "TextLabel") :: TextLabel
local meterValue = requireChild(meterWrap, "MeterValueLabel", "TextLabel") :: TextLabel
local chargeMeter = requireChild(meterWrap, "ChargeMeter", "Frame") :: Frame
local meterStroke = requireClass(chargeMeter, "UIStroke") :: UIStroke
local meterArea = requireChild(chargeMeter, "MeterArea", "Frame") :: Frame
local meterFill = requireChild(meterArea, "MeterFill", "Frame") :: Frame
local meterFillGrad = requireClass(meterFill, "UIGradient") :: UIGradient
local launchButton = requireChild(dock, "LaunchButton", "TextButton") :: TextButton
local pulseRing = requireChild(launchButton, "PulseRing", "Frame") :: Frame
local pulseRingScale = ensureScale(pulseRing, "PulseScale")
local pulseStroke = requireClass(pulseRing, "UIStroke") :: UIStroke
local launchLip = requireChild(launchButton, "Lip", "Frame") :: Frame
local launchFace = requireChild(launchButton, "Face", "Frame") :: Frame
local launchGrad = requireClass(launchFace, "UIGradient") :: UIGradient
local cooldownSweep = requireChild(launchFace, "CooldownSweep", "Frame") :: Frame
local launchLabel = requireChild(launchFace, "LaunchLabel", "TextLabel") :: TextLabel
local launchSubLabel = requireChild(launchFace, "LaunchSubLabel", "TextLabel") :: TextLabel

local toast = requireChild(hudRoot, "Toast", "Frame") :: Frame
local toastScale = requireChild(toast, "ToastScale", "UIScale") :: UIScale
local toastText = requireChild(toast, "ToastText", "TextLabel") :: TextLabel
local toastStroke = requireClass(toast, "UIStroke") :: UIStroke

local popupsLayer = requireChild(hudRoot, "PopupsLayer", "Frame") :: Frame

local modal = requireChild(hudRoot, "ShopModal", "Frame") :: Frame
local backdrop = requireChild(modal, "Backdrop", "TextButton") :: TextButton
local card = requireChild(modal, "Card", "Frame") :: Frame
local cardAura = requireChild(card, "Aura", "Frame") :: Frame
local cardScale = requireChild(card, "CardScale", "UIScale") :: UIScale
local closeButton = requireChild(card, "CloseButton", "TextButton") :: TextButton
local closeFace = requireChild(closeButton, "Face", "Frame") :: Frame
local cardContent = requireChild(card, "CardContent", "Frame") :: Frame
local currentBadge = requireChild(cardContent, "CurrentBadge", "Frame") :: Frame
local currentName = requireChild(currentBadge, "CurrentName", "TextLabel") :: TextLabel
local currentStats = requireChild(currentBadge, "CurrentStats", "TextLabel") :: TextLabel
local nextCard = requireChild(cardContent, "NextCard", "Frame") :: Frame
local nextCaption = requireChild(nextCard, "NextCaption", "TextLabel") :: TextLabel
local nextName = requireChild(nextCard, "NextName", "TextLabel") :: TextLabel
local nextTierLabel = requireChild(nextCard, "NextTier", "TextLabel") :: TextLabel
local chargeTile = requireChild(nextCard, "ChargeTile", "Frame") :: Frame
local nextCharge = requireChild(chargeTile, "NextCharge", "TextLabel") :: TextLabel
local luckTile = requireChild(nextCard, "LuckTile", "Frame") :: Frame
local nextLuck = requireChild(luckTile, "NextLuck", "TextLabel") :: TextLabel
local costTile = requireChild(nextCard, "CostTile", "Frame") :: Frame
local nextCost = requireChild(costTile, "NextCost", "TextLabel") :: TextLabel
local hintLabel = requireChild(nextCard, "HintLabel", "TextLabel") :: TextLabel
local hintSubLabel = requireChild(nextCard, "HintSubLabel", "TextLabel") :: TextLabel
local walletLabel = requireChild(cardContent, "WalletLabel", "TextLabel") :: TextLabel
local upgradeButton = requireChild(cardContent, "UpgradeButton", "TextButton") :: TextButton
local upgradeLip = requireChild(upgradeButton, "Lip", "Frame") :: Frame
local upgradeFace = requireChild(upgradeButton, "Face", "Frame") :: Frame
local upgradeGrad = requireClass(upgradeFace, "UIGradient") :: UIGradient
local upgradeLabel = requireChild(upgradeFace, "UpgradeLabel", "TextLabel") :: TextLabel
local upgradeSubLabel = requireChild(upgradeFace, "UpgradeSubLabel", "TextLabel") :: TextLabel

-- ===== Replicated stats =====
local leaderstats = player:WaitForChild("leaderstats")

local function statValue(name: string): IntValue
	local stat = leaderstats:WaitForChild(name)
	if not stat:IsA("IntValue") then
		error("PlasmaHud: leaderstats." .. name .. " must be an IntValue")
	end
	return stat :: IntValue
end

local chargeStat = statValue("Charge")
local creditsStat = statValue("Credits")
local bestAltitudeStat = statValue("BestAltitude")

-- ===== State =====
local currentZone: ZoneView = Zones[1]
local cooldownUntil = 0
local launchState = ""
local launchPulseActive = false
local pulseTweens: { Tween } = {}
local lastCharge = -1
local lastCredits = -1
local toastToken = 0
local toastFadeTweens: { Tween } = {}
local helpTipIndex = 0
local shopOpen = false
local shopCanBuy = false
local buyPending = false
local buyToken = 0
local lastUpgradeState = ""
local modalAnimToken = 0
local modalFitScale = 1
local modalFadeTween: Tween? = nil
local modalScaleTween: Tween? = nil
local dotAffordable = false
local dotPulseTween: Tween? = nil
local reducedMotion = false
local launchJuiceReset: () -> () = function() end
local upgradeJuiceReset: () -> () = function() end
local connections: { RBXScriptConnection } = {}
local popTweens: { [UIScale]: Tween } = {}
local popTokens: { [UIScale]: number } = {}
local popupToken = 0
local popupTweens: { Tween } = {}
local isDestroyed = false

local function track(connection: RBXScriptConnection): RBXScriptConnection
	table.insert(connections, connection)
	return connection
end

local function enforceButtonInput(button: TextButton)
	button.Active = true
	button.AutoButtonColor = false
	for _, desc in ipairs(button:GetDescendants()) do
		if desc:IsA("GuiObject") then
			desc.Active = false
		end
	end
end

local function enforceContainerPassive(container: GuiObject)
	container.Active = false
end

-- ===== Formatting and tier helpers =====
local function formatNumber(value: number): string
	if value ~= value or value == math.huge or value == -math.huge then
		return "0"
	end
	local formatted = tostring(math.floor(math.max(0, value)))
	while true do
		local nextFormatted, substitutions = string.gsub(formatted, "^(%d+)(%d%d%d)", "%1,%2")
		formatted = nextFormatted
		if substitutions == 0 then
			break
		end
	end
	return formatted
end

local function formatMultiplier(value: number): string
	if value ~= value or value == math.huge or value == -math.huge then
		return "1"
	end
	if math.abs(value - math.floor(value)) < 0.0001 then
		return tostring(math.floor(value))
	end
	local rounded = math.floor(value * 100 + 0.5) / 100
	local text = string.format("%.2f", rounded)
	text = string.gsub(text, "0+$", "")
	text = string.gsub(text, "%.$", "")
	return text
end

local function getCurrentTierIndex(): number
	local raw = player:GetAttribute("CapacitorTierIndex")
	if type(raw) ~= "number" or raw ~= raw or raw == math.huge or raw == -math.huge then
		return 1
	end
	return math.clamp(math.floor(raw), 1, MAX_TIER)
end

local function getCurrentTier(): CapacitorTierView
	return Tiers[getCurrentTierIndex()] or Tiers[1]
end

local function getNextTier(): CapacitorTierView?
	local nextTier: CapacitorTierView? = Tiers[getCurrentTierIndex() + 1]
	return nextTier
end

local function refreshReducedMotion()
	local ok, value = pcall(function()
		return GuiService.ReducedMotionEnabled
	end)
	reducedMotion = ok and value == true
end
refreshReducedMotion()
pcall(function()
	track(GuiService:GetPropertyChangedSignal("ReducedMotionEnabled"):Connect(refreshReducedMotion))
end)

enforceContainerPassive(hudRoot)
enforceContainerPassive(dock)
enforceContainerPassive(rail)
enforceContainerPassive(popupsLayer)
enforceContainerPassive(modal)
enforceButtonInput(shopButton)
enforceButtonInput(helpButton)
enforceButtonInput(closeButton)
enforceButtonInput(launchButton)
enforceButtonInput(upgradeButton)
backdrop.Active = true
backdrop.AutoButtonColor = false

-- ===== Toast =====
local function cancelToastFades()
	for _, tween in ipairs(toastFadeTweens) do
		tween:Cancel()
	end
	table.clear(toastFadeTweens)
end

local function setToastVisual(bgTransparency: number, textTransparency: number, strokeTransparency: number)
	toast.BackgroundTransparency = bgTransparency
	toastText.TextTransparency = textTransparency
	toastStroke.Transparency = strokeTransparency
end

local function showToast(message: string, holdTime: number?)
	toastToken += 1
	local token = toastToken
	cancelToastFades()
	toastText.Text = message
	toast.Visible = true
	setToastVisual(0, 0, 0)
	if not reducedMotion then
		local popTween = TweenService:Create(toastScale, TweenInfo.new(0.22, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 })
		toastScale.Scale = 0.86
		popTween:Play()
	else
		toastScale.Scale = 1
	end
	local hold = holdTime or 2.4
	task.delay(hold, function()
		if token ~= toastToken or not toast.Visible then
			return
		end
		cancelToastFades()
		local fade = TweenService:Create(toast, TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { BackgroundTransparency = 1 })
		local fadeText = TweenService:Create(toastText, TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { TextTransparency = 1 })
		local fadeStroke = TweenService:Create(toastStroke, TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { Transparency = 1 })
		table.insert(toastFadeTweens, fade)
		table.insert(toastFadeTweens, fadeText)
		table.insert(toastFadeTweens, fadeStroke)
		fade:Play()
		fadeText:Play()
		fadeStroke:Play()
		fade.Completed:Connect(function(playbackState)
			if playbackState == Enum.PlaybackState.Completed and token == toastToken then
				toast.Visible = false
				setToastVisual(0, 0, 0)
				toastScale.Scale = 1
			end
		end)
	end)
end

local function popScale(scaleObj: UIScale, peak: number)
	if reducedMotion then
		scaleObj.Scale = 1
		return
	end
	local prev = popTweens[scaleObj]
	if prev then
		prev:Cancel()
		popTweens[scaleObj] = nil
	end
	local token = (popTokens[scaleObj] or 0) + 1
	popTokens[scaleObj] = token
	local up = TweenService:Create(scaleObj, TweenInfo.new(0.09, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Scale = peak })
	popTweens[scaleObj] = up
	up:Play()
	up.Completed:Connect(function(playbackState)
		if playbackState ~= Enum.PlaybackState.Completed or popTokens[scaleObj] ~= token or isDestroyed then
			return
		end
		local down = TweenService:Create(scaleObj, TweenInfo.new(0.22, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 })
		popTweens[scaleObj] = down
		down:Play()
		down.Completed:Connect(function(downState)
			if downState == Enum.PlaybackState.Completed and popTokens[scaleObj] == token then
				popTweens[scaleObj] = nil
			end
		end)
	end)
end

-- ===== Button hover / press squish =====
local function bindJuice(button: TextButton, face: Frame, isEnabled: (() -> boolean)?, hoverScale: number?, pressScale: number?): () -> ()
	local scale = requireChild(button, "JuiceScale", "UIScale") :: UIScale
	local baseFacePos = face.Position
	local hoverTarget = hoverScale or 1.05
	local pressTarget = pressScale or 0.93
	local hovered = false
	local pressed = false
	local scaleTween: Tween? = nil
	local faceTween: Tween? = nil

	local function isOn(): boolean
		if isEnabled then
			return isEnabled()
		end
		return true
	end

	local function playScale(target: number, duration: number, style: Enum.EasingStyle)
		if reducedMotion then
			scale.Scale = 1
			return
		end
		if scaleTween then
			scaleTween:Cancel()
		end
		local tween = TweenService:Create(scale, TweenInfo.new(duration, style, Enum.EasingDirection.Out), { Scale = target })
		scaleTween = tween
		tween:Play()
	end

	local function playFace(target: UDim2, duration: number, style: Enum.EasingStyle)
		if reducedMotion then
			face.Position = baseFacePos
			return
		end
		if faceTween then
			faceTween:Cancel()
		end
		local tween = TweenService:Create(face, TweenInfo.new(duration, style, Enum.EasingDirection.Out), { Position = target })
		faceTween = tween
		tween:Play()
	end

	local function reset()
		hovered = false
		pressed = false
		if scaleTween then
			scaleTween:Cancel()
			scaleTween = nil
		end
		if faceTween then
			faceTween:Cancel()
			faceTween = nil
		end
		scale.Scale = 1
		face.Position = baseFacePos
	end

	local function releasePress()
		if not pressed then
			return
		end
		pressed = false
		playFace(baseFacePos, 0.12, Enum.EasingStyle.Quad)
		if isOn() then
			playScale(if hovered then hoverTarget else 1, 0.16, Enum.EasingStyle.Back)
		else
			playScale(1, 0.1, Enum.EasingStyle.Quad)
		end
	end

	track(button.MouseEnter:Connect(function()
		hovered = true
		if pressed or not isOn() then
			return
		end
		playScale(hoverTarget, 0.12, Enum.EasingStyle.Quad)
	end))
	track(button.MouseLeave:Connect(function()
		hovered = false
		if pressed then
			return
		end
		if isOn() then
			playFace(baseFacePos, 0.1, Enum.EasingStyle.Quad)
			playScale(1, 0.12, Enum.EasingStyle.Quad)
		else
			reset()
		end
	end))
	track(button.InputBegan:Connect(function(input: InputObject)
		local inputType = input.UserInputType
		if inputType ~= Enum.UserInputType.MouseButton1 and inputType ~= Enum.UserInputType.Touch then
			return
		end
		if pressed or not isOn() then
			return
		end
		pressed = true
		playScale(pressTarget, 0.07, Enum.EasingStyle.Quad)
		playFace(baseFacePos + UDim2.fromOffset(0, 4), 0.06, Enum.EasingStyle.Quad)
	end))
	track(button.InputEnded:Connect(function(input: InputObject)
		local inputType = input.UserInputType
		if inputType ~= Enum.UserInputType.MouseButton1 and inputType ~= Enum.UserInputType.Touch then
			return
		end
		releasePress()
	end))
	track(UserInputService.InputEnded:Connect(function(input: InputObject)
		local inputType = input.UserInputType
		if inputType ~= Enum.UserInputType.MouseButton1 and inputType ~= Enum.UserInputType.Touch then
			return
		end
		releasePress()
	end))
	return reset
end

bindJuice(shopButton, shopFace, nil, 1.06, 0.92)
bindJuice(helpButton, helpFace, nil, 1.06, 0.92)
bindJuice(closeButton, closeFace, nil, 1.08, 0.9)
launchJuiceReset = bindJuice(launchButton, launchFace, function()
	return launchState == "ready"
end, 1.035, 0.95)
upgradeJuiceReset = bindJuice(upgradeButton, upgradeFace, function()
	return shopOpen and shopCanBuy
end, 1.03, 0.95)

-- ===== Charge meter =====
local meterTween: Tween? = nil
local function refreshChargeMeter(animate: boolean)
	local charge = math.max(0, chargeStat.Value)
	meterValue.Text = formatNumber(charge) .. " CHARGE"
	meterValue.TextSize = if #meterValue.Text > 14 then 11 else 14
	local target = math.clamp(charge / METER_FULL_CHARGE, 0, 1)
	if meterTween then
		meterTween:Cancel()
		meterTween = nil
	end
	if animate and not reducedMotion then
		meterTween = TweenService:Create(meterFill, TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Size = UDim2.fromScale(target, 1) })
		meterTween:Play()
	else
		meterFill.Size = UDim2.fromScale(target, 1)
	end
	if charge > 0 then
		meterStroke.Color = COL_CYAN
		meterStroke.Transparency = 0
		meterFillGrad.Color = if target >= 1 then GRAD_METER_FULL else GRAD_METER_NORMAL
	else
		meterStroke.Color = Color3.fromRGB(3, 8, 17)
		meterFillGrad.Color = GRAD_METER_NORMAL
	end
	meterCaption.Text = if target >= 1 then "CHARGE METER - MAX!" else "CHARGE METER"
end

-- ===== Floating throw popups =====
local function clearPopups()
	popupToken += 1
	for _, tween in ipairs(popupTweens) do
		tween:Cancel()
	end
	table.clear(popupTweens)
	for _, child in ipairs(popupsLayer:GetChildren()) do
		child:Destroy()
	end
end

local function makePopupGroup(name: string, yOffset: number, width: number, height: number, zIndex: number): (CanvasGroup, UIScale)
	local group = Instance.new("CanvasGroup")
	group.Name = name
	group.AnchorPoint = Vector2.new(0.5, 0.5)
	group.Position = UDim2.new(0.5, 0, 0.5, yOffset)
	group.Size = UDim2.fromOffset(width, height)
	group.BackgroundTransparency = 1
	group.BorderSizePixel = 0
	group.Active = false
	group.ZIndex = zIndex
	group.Parent = popupsLayer
	local scale = Instance.new("UIScale")
	scale.Name = "PopScale"
	scale.Scale = 1
	scale.Parent = group
	return group, scale
end

local function makeFloatingText(name: string, text: string, yOffset: number, width: number, height: number, maxTextSize: number, color: Color3, strokeColor: Color3, zIndex: number): (CanvasGroup, UIScale)
	local group, scale = makePopupGroup(name, yOffset, width, height, zIndex)
	local label = Instance.new("TextLabel")
	label.Name = "Label"
	label.BackgroundTransparency = 1
	label.BorderSizePixel = 0
	label.Size = UDim2.fromScale(1, 1)
	label.Text = text
	label.FontFace = F_TITLE
	label.TextScaled = true
	label.TextColor3 = color
	label.TextXAlignment = Enum.TextXAlignment.Center
	label.TextYAlignment = Enum.TextYAlignment.Center
	label.ZIndex = zIndex + 1
	label.Parent = group
	local sizeConstraint = Instance.new("UITextSizeConstraint")
	sizeConstraint.MaxTextSize = maxTextSize
	sizeConstraint.MinTextSize = 12
	sizeConstraint.Parent = label
	local stroke = Instance.new("UIStroke")
	stroke.Color = strokeColor
	stroke.Thickness = 4
	stroke.LineJoinMode = Enum.LineJoinMode.Round
	stroke.Parent = label
	return group, scale
end

local function makeRecordBanner(width: number, zIndex: number): (CanvasGroup, UIScale)
	local group, scale = makePopupGroup("RecordBanner", 0, math.min(width, 350), 56, zIndex)
	local plate = Instance.new("Frame")
	plate.Name = "Plate"
	plate.AnchorPoint = Vector2.new(0.5, 0.5)
	plate.Position = UDim2.fromScale(0.5, 0.5)
	plate.Size = UDim2.fromScale(1, 1)
	plate.BackgroundColor3 = COL_WHITE
	plate.BorderSizePixel = 0
	plate.ZIndex = zIndex
	plate.Parent = group
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 16)
	corner.Parent = plate
	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(74, 40, 2)
	stroke.Thickness = 3
	stroke.LineJoinMode = Enum.LineJoinMode.Round
	stroke.Parent = plate
	local grad = Instance.new("UIGradient")
	grad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 246, 160)),
		ColorSequenceKeypoint.new(0.45, Color3.fromRGB(255, 200, 54)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(236, 138, 16)),
	})
	grad.Rotation = 90
	grad.Parent = plate
	local label = Instance.new("TextLabel")
	label.Name = "Label"
	label.BackgroundTransparency = 1
	label.BorderSizePixel = 0
	label.Size = UDim2.fromScale(1, 1)
	label.Text = "★ NEW RECORD! ★"
	label.FontFace = F_TITLE
	label.TextScaled = true
	label.TextColor3 = COL_WHITE
	label.TextXAlignment = Enum.TextXAlignment.Center
	label.TextYAlignment = Enum.TextYAlignment.Center
	label.ZIndex = zIndex + 1
	label.Parent = group
	local sizeConstraint = Instance.new("UITextSizeConstraint")
	sizeConstraint.MaxTextSize = 29
	sizeConstraint.MinTextSize = 14
	sizeConstraint.Parent = label
	local labelStroke = Instance.new("UIStroke")
	labelStroke.Color = Color3.fromRGB(84, 42, 0)
	labelStroke.Thickness = 3
	labelStroke.LineJoinMode = Enum.LineJoinMode.Round
	labelStroke.Parent = label
	return group, scale
end

local function runPopup(token: number, group: CanvasGroup, scale: UIScale, yStart: number, yMid: number, yEnd: number, popStyle: Enum.EasingStyle, popDuration: number, delayIn: number, holdTime: number)
	group.Position = UDim2.new(0.5, 0, 0.5, yStart)
	if reducedMotion then
		group.Position = UDim2.new(0.5, 0, 0.5, yMid)
		scale.Scale = 1
		task.delay(delayIn + holdTime, function()
			if token == popupToken and group.Parent then
				group:Destroy()
			end
		end)
		return
	end
	scale.Scale = 0.25
	group.GroupTransparency = 0
	local function begin()
		if token ~= popupToken or not group.Parent or isDestroyed then
			return
		end
		local pop = TweenService:Create(scale, TweenInfo.new(popDuration, popStyle, Enum.EasingDirection.Out), { Scale = 1 })
		local lift = TweenService:Create(group, TweenInfo.new(0.42, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Position = UDim2.new(0.5, 0, 0.5, yMid) })
		table.insert(popupTweens, pop)
		table.insert(popupTweens, lift)
		pop:Play()
		lift:Play()
		task.delay(holdTime, function()
			if token ~= popupToken or not group.Parent or isDestroyed then
				return
			end
			local floatTween = TweenService:Create(group, TweenInfo.new(0.52, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { Position = UDim2.new(0.5, 0, 0.5, yEnd), GroupTransparency = 1 })
			table.insert(popupTweens, floatTween)
			floatTween:Play()
			floatTween.Completed:Connect(function(playbackState)
				if playbackState == Enum.PlaybackState.Completed and token == popupToken and group.Parent then
					group:Destroy()
				end
			end)
		end)
	end
	if delayIn > 0 then
		task.delay(delayIn, begin)
	else
		begin()
	end
end

local function showThrowPopups(payload: unknown)
	if type(payload) ~= "table" then
		return
	end
	local result: any = payload
	local altitude = result.Altitude
	local creditsEarned = result.CreditsEarned
	if type(altitude) ~= "number" or type(creditsEarned) ~= "number" then
		return
	end
	clearPopups()
	local token = popupToken
	local viewportW = math.max(popupsLayer.AbsoluteSize.X, 280)
	local textW = math.clamp(viewportW * 0.86, 250, 560)
	local newRecord = result.NewRecord == true
	if newRecord then
		local banner, bannerScale = makeRecordBanner(textW, 28)
		runPopup(token, banner, bannerScale, -62, -98, -164, Enum.EasingStyle.Elastic, 0.62, 0, 1.15)
	end
	local altGroup, altScale = makeFloatingText("AltitudePopup", formatNumber(altitude) .. " m!", -12, textW, 82, 64, COL_WHITE, Color3.fromRGB(4, 16, 36), 27)
	runPopup(token, altGroup, altScale, 20, -12, -104, Enum.EasingStyle.Back, 0.36, 0, 0.85)
	local credGroup, credScale = makeFloatingText("CreditsPopup", "+" .. formatNumber(creditsEarned) .. " CREDITS", 58, textW, 46, 36, Color3.fromRGB(255, 224, 104), Color3.fromRGB(50, 26, 0), 27)
	runPopup(token, credGroup, credScale, 88, 58, -20, Enum.EasingStyle.Back, 0.36, 0.09, 0.72)
end

-- ===== Launch button state machine =====
local function cancelPulseTweens()
	for _, tween in ipairs(pulseTweens) do
		tween:Cancel()
	end
	table.clear(pulseTweens)
end

local function updatePulse(shouldPulse: boolean)
	if shouldPulse and not reducedMotion then
		if launchPulseActive then
			return
		end
		launchPulseActive = true
		pulseRing.Visible = true
		local function cycle()
			if not launchPulseActive then
				return
			end
			pulseRingScale.Scale = 0.98
			pulseStroke.Transparency = 0.18
			local grow = TweenService:Create(pulseRingScale, TweenInfo.new(0.9, Enum.EasingStyle.Sine, Enum.EasingDirection.Out), { Scale = 1.07 })
			local fade = TweenService:Create(pulseStroke, TweenInfo.new(0.9, Enum.EasingStyle.Sine, Enum.EasingDirection.Out), { Transparency = 1 })
			table.insert(pulseTweens, grow)
			table.insert(pulseTweens, fade)
			grow:Play()
			fade:Play()
			grow.Completed:Connect(function(playbackState)
				if playbackState == Enum.PlaybackState.Completed and launchPulseActive then
					cycle()
				end
			end)
		end
		cycle()
		return
	end
	if launchPulseActive then
		launchPulseActive = false
		cancelPulseTweens()
		pulseRing.Visible = false
		pulseRingScale.Scale = 1
		pulseStroke.Transparency = 0.25
	end
end

local function refreshLaunchButton()
	local remaining = cooldownUntil - os.clock()
	local charge = chargeStat.Value
	local tier = getCurrentTier()
	local state: string
	if remaining > 0 then
		state = "cooldown"
	elseif charge <= 0 then
		state = "disabled"
	else
		state = "ready"
	end

	if state ~= launchState then
		local previous = launchState
		launchState = state
		if state == "ready" then
			launchGrad.Color = GRAD_LAUNCH_READY
			launchLabel.TextColor3 = COL_WHITE
			launchSubLabel.TextColor3 = Color3.fromRGB(232, 252, 255)
		elseif state == "cooldown" then
			launchGrad.Color = GRAD_LAUNCH_COOLDOWN
			launchLabel.TextColor3 = Color3.fromRGB(228, 238, 250)
			launchSubLabel.TextColor3 = Color3.fromRGB(220, 234, 250)
		else
			launchGrad.Color = GRAD_LAUNCH_DISABLED
			launchLabel.TextColor3 = Color3.fromRGB(176, 190, 210)
			launchSubLabel.TextColor3 = Color3.fromRGB(150, 168, 192)
		end
		if previous == "ready" and state ~= "ready" then
			launchJuiceReset()
		end
	end

	if state == "cooldown" then
		cooldownSweep.Visible = true
		local total = math.max(THROW_COOLDOWN, 0.01)
		local elapsed = math.clamp(1 - remaining / total, 0, 1)
		cooldownSweep.Size = UDim2.fromScale(elapsed, 1)
		launchSubLabel.Text = string.format("COOLDOWN %.1fs", remaining)
	elseif state == "disabled" then
		cooldownSweep.Visible = false
		launchSubLabel.Text = "TAP " .. string.upper(tier.Name) .. " TO CHARGE"
	else
		cooldownSweep.Visible = false
		launchSubLabel.Text = "THROW " .. formatNumber(charge) .. " CHARGE"
	end
	updatePulse(state == "ready")
end

-- ===== Stat pills =====
local function refreshCharge(animate: boolean)
	local value = math.max(0, chargeStat.Value)
	local text = formatNumber(value)
	chargeValue.Text = text
	chargeValue.TextSize = if #text > 9 then 19 elseif #text > 7 then 23 else 28
	local loaded = player:GetAttribute("DataLoaded") == true
	chargeTierLabel.Text = if loaded then getCurrentTier().Name else "Loading..."
	refreshChargeMeter(animate)
	refreshLaunchButton()
	if animate and lastCharge >= 0 and value > lastCharge then
		popScale(chargeBadgeScale, 1.18)
		popScale(chargePillPop, 1.06)
	end
	lastCharge = value
end

-- ===== Shop notification dot =====
local function refreshShopDot(credits: number, nextTier: CapacitorTierView?, loaded: boolean)
	local affordable = loaded and nextTier ~= nil and credits >= nextTier.Cost
	if nextTier == nil then
		dotAffordable = false
		if dotPulseTween then
			dotPulseTween:Cancel()
			dotPulseTween = nil
		end
		notifyPulse.Scale = 1
		notifyDot.Visible = false
		return
	end
	notifyDot.Visible = true
	notifyDot.BackgroundColor3 = if affordable then COL_GREEN else COL_RED
	notifyDotStroke.Color = if affordable then Color3.fromRGB(5, 40, 20) else Color3.fromRGB(56, 6, 12)
	if affordable == dotAffordable then
		return
	end
	dotAffordable = affordable
	if dotPulseTween then
		dotPulseTween:Cancel()
		dotPulseTween = nil
	end
	notifyPulse.Scale = 1
	if affordable and not reducedMotion then
		local tween = TweenService:Create(notifyPulse, TweenInfo.new(0.5, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true), { Scale = 1.28 })
		dotPulseTween = tween
		tween:Play()
	end
end

-- ===== Upgrade Shop modal content =====
local function setUpgradeButton(labelText: string, subText: string, state: string)
	upgradeLabel.Text = labelText
	upgradeSubLabel.Text = subText
	if state == lastUpgradeState then
		return
	end
	lastUpgradeState = state
	if state == "ready" then
		upgradeGrad.Color = GRAD_UPGRADE_READY
		upgradeLip.BackgroundColor3 = Color3.fromRGB(4, 68, 38)
		upgradeLabel.TextColor3 = COL_WHITE
		upgradeSubLabel.TextColor3 = Color3.fromRGB(228, 255, 236)
	elseif state == "max" then
		upgradeGrad.Color = GRAD_UPGRADE_MAX
		upgradeLip.BackgroundColor3 = Color3.fromRGB(84, 52, 6)
		upgradeLabel.TextColor3 = Color3.fromRGB(255, 252, 232)
		upgradeSubLabel.TextColor3 = Color3.fromRGB(255, 236, 178)
	else
		upgradeGrad.Color = GRAD_UPGRADE_DISABLED
		upgradeLip.BackgroundColor3 = Color3.fromRGB(20, 28, 42)
		upgradeLabel.TextColor3 = Color3.fromRGB(206, 218, 232)
		upgradeSubLabel.TextColor3 = Color3.fromRGB(158, 176, 198)
	end
	if state ~= "ready" then
		upgradeJuiceReset()
	end
end

local function refreshShop()
	local currentTier = getCurrentTier()
	local nextTier = getNextTier()
	local credits = creditsStat.Value
	local loaded = player:GetAttribute("DataLoaded") == true
	local zoneLuck = currentZone.LuckMultiplier

	currentName.Text = currentTier.Name
	currentStats.Text = formatNumber(currentTier.ChargePerClick) .. " / CLICK"
	nextLuck.Text = formatMultiplier(zoneLuck) .. "x"
	walletLabel.Text = "YOUR CREDITS: " .. formatNumber(credits)

	if nextTier then
		nextCaption.Text = "NEXT CAPACITOR"
		nextName.Text = nextTier.Name
		nextTierLabel.Text = "TIER " .. tostring(nextTier.Index) .. " OF " .. tostring(MAX_TIER)
		nextCharge.Text = formatNumber(nextTier.ChargePerClick)
		nextCost.Text = formatNumber(nextTier.Cost)
		hintLabel.Text = "+" .. formatNumber(math.max(0, nextTier.ChargePerClick - currentTier.ChargePerClick)) .. " CHARGE PER CLICK"
		hintSubLabel.Text = "LUCK " .. formatMultiplier(zoneLuck) .. "x FROM " .. string.upper(currentZone.Name) .. " ZONE"
		if buyPending then
			shopCanBuy = false
			setUpgradeButton("PURCHASING...", "PLEASE WAIT", "disabled")
		elseif not loaded then
			shopCanBuy = false
			setUpgradeButton("UPGRADE", "LOADING SAVE DATA...", "disabled")
		elseif credits >= nextTier.Cost then
			shopCanBuy = true
			setUpgradeButton("UPGRADE", formatNumber(nextTier.Cost) .. " CREDITS", "ready")
		else
			shopCanBuy = false
			setUpgradeButton("UPGRADE", "NEED " .. formatNumber(nextTier.Cost - credits) .. " MORE CREDITS", "disabled")
		end
	else
		shopCanBuy = false
		nextCaption.Text = "MAXIMUM POWER"
		nextName.Text = currentTier.Name
		nextTierLabel.Text = "TIER " .. tostring(MAX_TIER) .. " OF " .. tostring(MAX_TIER)
		nextCharge.Text = formatNumber(currentTier.ChargePerClick)
		nextCost.Text = "MAX"
		hintLabel.Text = "MAX TIER REACHED"
		hintSubLabel.Text = "ALL " .. tostring(MAX_TIER) .. " CAPACITORS UNLOCKED"
		setUpgradeButton("MAX TIER REACHED", "ALL CAPACITORS UNLOCKED", "max")
	end
	refreshShopDot(credits, nextTier, loaded)
end

local function refreshCredits(animate: boolean)
	local value = math.max(0, creditsStat.Value)
	local text = formatNumber(value)
	creditsValue.Text = text
	creditsValue.TextSize = if #text > 9 then 19 elseif #text > 7 then 23 else 28
	if animate and lastCredits >= 0 and value > lastCredits then
		popScale(creditsBadgeScale, 1.18)
		popScale(creditsPillPop, 1.06)
	end
	lastCredits = value
	refreshShop()
end

local function refreshTier()
	local loaded = player:GetAttribute("DataLoaded") == true
	chargeTierLabel.Text = if loaded then getCurrentTier().Name else "Loading..."
	refreshChargeMeter(false)
	refreshLaunchButton()
	refreshShop()
end

local function refreshDataLoaded()
	refreshTier()
	refreshCredits(false)
end

local function refreshZone()
	local best = math.max(0, bestAltitudeStat.Value)
	bestLabel.Text = "BEST: " .. formatNumber(best) .. " m"
	local zone: ZoneView = GameConfig.GetZoneForAltitude(best) :: any
	currentZone = zone
	local nextZone: ZoneView? = Zones[zone.Index + 1]
	zoneNameLabel.Text = zone.Name
	zoneNameLabel.TextColor3 = zone.TrailColor
	zoneBannerStroke.Color = zone.TrailColor
	local progress = 1
	if nextZone then
		local span = nextZone.MinAltitude - zone.MinAltitude
		progress = if span > 0 then math.clamp((best - zone.MinAltitude) / span, 0, 1) else 0
	end
	progressFill.Size = UDim2.fromScale(progress, 1)
	local light = zone.TrailColor:Lerp(COL_WHITE, 0.55)
	progressFillGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, light),
		ColorSequenceKeypoint.new(1, zone.TrailColor),
	})
	refreshShop()
end

local function isGamepadPreferred(): boolean
	local ok, value = pcall(function()
		return GuiService.PreferredInput
	end)
	return ok and value == Enum.PreferredInput.Gamepad
end

local function focusModal()
	if not isGamepadPreferred() then
		return
	end
	pcall(function()
		GuiService.SelectedObject = if shopCanBuy then upgradeButton else closeButton
	end)
end

local function releaseFocus()
	local selected = GuiService.SelectedObject
	if selected and selected:IsDescendantOf(modal) then
		pcall(function()
			GuiService.SelectedObject = nil
		end)
	end
end

local function cancelModalTweens()
	if modalFadeTween then
		modalFadeTween:Cancel()
		modalFadeTween = nil
	end
	if modalScaleTween then
		modalScaleTween:Cancel()
		modalScaleTween = nil
	end
end

local function computeModalFit(w: number, h: number): number
	if w <= 0 or h <= 0 then
		return 1
	end
	return math.clamp(math.min((w - 24) / 420, (h - 24) / 440), 0.5, 1)
end

local function setShopOpen(open: boolean)
	if open == shopOpen then
		return
	end
	shopOpen = open
	modalAnimToken += 1
	local token = modalAnimToken
	cancelModalTweens()
	if open then
		modalFitScale = computeModalFit(hudRoot.AbsoluteSize.X, hudRoot.AbsoluteSize.Y)
		refreshShop()
		modal.Visible = true
		backdrop.BackgroundTransparency = 1
		cardAura.Transparency = 0.6
		if reducedMotion then
			backdrop.BackgroundTransparency = 0.32
			cardScale.Scale = modalFitScale
		else
			cardScale.Scale = modalFitScale * 0.78
			local fadeTween = TweenService:Create(backdrop, TweenInfo.new(0.2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { BackgroundTransparency = 0.32 })
			local scaleTween = TweenService:Create(cardScale, TweenInfo.new(0.3, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = modalFitScale })
			modalFadeTween = fadeTween
			modalScaleTween = scaleTween
			fadeTween:Play()
			scaleTween:Play()
		end
		focusModal()
		return
	end
	releaseFocus()
	if reducedMotion then
		modal.Visible = false
		cardScale.Scale = modalFitScale
		return
	end
	local fadeTween = TweenService:Create(backdrop, TweenInfo.new(0.14, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { BackgroundTransparency = 1 })
	local scaleTween = TweenService:Create(cardScale, TweenInfo.new(0.14, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { Scale = modalFitScale * 0.86 })
	modalFadeTween = fadeTween
	modalScaleTween = scaleTween
	fadeTween:Play()
	scaleTween:Play()
	fadeTween.Completed:Connect(function(playbackState)
		if playbackState == Enum.PlaybackState.Completed and token == modalAnimToken and not shopOpen then
			modal.Visible = false
			cardScale.Scale = modalFitScale
		end
	end)
end

-- ===== Responsive layout =====
local lastViewportSize = Vector2.new(0, 0)

local function applyLayout()
	local viewport = hudRoot.AbsoluteSize
	local w = viewport.X
	local h = viewport.Y
	if w <= 0 or h <= 0 then
		return
	end

	local mode: string
	if w < 600 then
		mode = "stacked"
	elseif w < 900 then
		mode = "compact"
	else
		mode = "wide"
	end

	-- Top-left stat pills
	local pillW: number
	local pillGap: number
	local padX: number
	if mode == "stacked" then
		pillW = 172
		pillGap = 6
		padX = 8
	elseif mode == "compact" then
		pillW = 186
		pillGap = 7
		padX = 8
	else
		pillW = 236
		pillGap = 8
		padX = 10
	end
	topLeft.Position = UDim2.fromOffset(padX, if mode == "stacked" then 6 else 8)
	topLeft.Size = UDim2.fromOffset(pillW, 0)
	topLeftList.Padding = UDim.new(0, pillGap)

	-- Slim zone banner
	local bannerW: number
	local bannerH: number
	local bannerY: number
	if mode == "stacked" then
		bannerW = math.clamp(w - 20, 200, 360)
		bannerH = 44
		bannerY = 6 + 58 + pillGap + 52 + 8
	elseif mode == "compact" then
		bannerW = math.clamp(w - 2 * (pillW + padX + 10), 196, 300)
		bannerH = 48
		bannerY = 8
	else
		bannerW = 390
		bannerH = 50
		bannerY = 8
	end
	zoneBanner.Position = UDim2.new(0.5, 0, 0, bannerY)
	zoneBanner.Size = UDim2.fromOffset(bannerW, bannerH)
	bestLabel.Position = UDim2.new(0, 12, 0, 2)
	bestLabel.Size = UDim2.new(0.42, -12, 0, bannerH - 20)
	zoneNameLabel.Position = UDim2.new(1, -12, 0, 2)
	zoneNameLabel.Size = UDim2.new(0.58, -12, 0, bannerH - 20)
	progressTrack.Position = UDim2.new(0, 12, 0, bannerH - 16)
	progressTrack.Size = UDim2.new(1, -24, 0, 10)

	-- Right-side action rail
	local btnW: number
	local btnH: number
	local railPad: number
	local railGap: number
	if mode == "stacked" then
		btnW = 54
		btnH = 60
		railPad = 8
		railGap = 7
	elseif mode == "compact" then
		btnW = 56
		btnH = 62
		railPad = 10
		railGap = 8
	else
		btnW = 62
		btnH = 68
		railPad = 16
		railGap = 8
	end
	rail.Position = UDim2.new(1, -railPad, 0.5, -4)
	rail.Size = UDim2.fromOffset(btnW, 0)
	railList.Padding = UDim.new(0, railGap)
	shopButton.Size = UDim2.fromOffset(btnW, btnH)
	helpButton.Size = UDim2.fromOffset(btnW, btnH)

	-- Bottom-center launch dock
	local dockW: number
	if mode == "stacked" then
		dockW = math.clamp(w - 24, 240, 330)
	elseif mode == "compact" then
		dockW = math.clamp(w - 2 * (railPad + btnW + 16), 260, 320)
	else
		dockW = 340
	end
	dock.AnchorPoint = Vector2.new(0.5, 1)
	dock.Position = UDim2.new(0.5, 0, 1, -88)
	dock.Size = UDim2.fromOffset(dockW, 0)

	-- Toast directly under the zone banner
	toast.Position = UDim2.new(0.5, 0, 0, bannerY + bannerH + 6)
	toast.Size = UDim2.fromOffset(math.clamp(w - 24, 220, 380), 38)

	-- Centered shop modal fit
	modalFitScale = computeModalFit(w, h)
	if not shopOpen then
		cardScale.Scale = modalFitScale
	end
end

local function onViewportChanged()
	local size = hudRoot.AbsoluteSize
	if size == lastViewportSize then
		return
	end
	lastViewportSize = size
	applyLayout()
end

-- ===== Event wiring =====
local helpTips = {
	"TAP YOUR CAPACITOR TOOL TO CHARGE THE CORE!",
	"PRESS LAUNCH TO THROW YOUR CHARGE FOR CREDITS!",
	"SPEND CREDITS IN THE SHOP TO UPGRADE YOUR CAPACITOR!",
	"THROW HIGHER TO REACH LUCKIER ALTITUDE ZONES!",
}

track(shopButton.Activated:Connect(function()
	setShopOpen(not shopOpen)
end))

track(helpButton.Activated:Connect(function()
	helpTipIndex = (helpTipIndex % #helpTips) + 1
	showToast(helpTips[helpTipIndex], 3.2)
end))

track(closeButton.Activated:Connect(function()
	setShopOpen(false)
end))

track(backdrop.Activated:Connect(function()
	setShopOpen(false)
end))

track(UserInputService.InputBegan:Connect(function(input: InputObject)
	if not shopOpen then
		return
	end
	if input.KeyCode == Enum.KeyCode.Escape or input.KeyCode == Enum.KeyCode.ButtonB then
		setShopOpen(false)
	end
end))

track(upgradeButton.Activated:Connect(function()
	if not shopOpen or buyPending or not shopCanBuy then
		return
	end
	if player:GetAttribute("DataLoaded") ~= true then
		return
	end
	local nextTier = getNextTier()
	if not nextTier then
		return
	end
	buyPending = true
	buyToken += 1
	local token = buyToken
	refreshShop()
	BuyTierEvent:FireServer(nextTier.Index)

	-- Safety net: if the server never answers, re-enable the button after a short wait.
	task.delay(3, function()
		if token == buyToken and buyPending and not isDestroyed then
			buyPending = false
			refreshShop()
		end
	end)
end))

track(BuyTierEvent.OnClientEvent:Connect(function(payload: unknown)
	if type(payload) ~= "table" then
		return
	end
	local result: any = payload
	buyPending = false
	buyToken += 1
	refreshShop()

	if result.Success == true then
		local tierName = if type(result.TierName) == "string" then result.TierName else "NEW CAPACITOR"
		local chargePerClick = if type(result.ChargePerClick) == "number" then formatNumber(result.ChargePerClick) else "?"
		showToast("UPGRADED TO " .. string.upper(tierName) .. "! +" .. chargePerClick .. " CHARGE / CLICK", 2.8)
		return
	end

	local message = "PURCHASE REJECTED."
	if result.Reason == "InsufficientCredits" then
		message = "NOT ENOUGH CREDITS FOR THIS UPGRADE."
	elseif result.Reason == "OutOfOrder" then
		message = "THAT UPGRADE IS NO LONGER AVAILABLE."
	elseif result.Reason == "MaxTier" then
		message = "MAX TIER ALREADY REACHED."
	elseif result.Reason == "DataUnavailable" then
		message = "SAVE DATA UNAVAILABLE - PURCHASE DISABLED."
	end
	showToast(message)
end))

track(launchButton.Activated:Connect(function()
	if os.clock() < cooldownUntil then
		return
	end
	if chargeStat.Value <= 0 then
		return
	end
	if player:GetAttribute("DataLoaded") ~= true then
		showToast("LOADING SAVE DATA - TRY AGAIN IN A MOMENT.")
		return
	end
	cooldownUntil = os.clock() + THROW_COOLDOWN
	refreshLaunchButton()
	ThrowEvent:FireServer()
end))

track(ThrowEvent.OnClientEvent:Connect(showThrowPopups))

track(RunService.Heartbeat:Connect(function()
	if cooldownUntil <= 0 then
		return
	end
	if os.clock() >= cooldownUntil then
		cooldownUntil = 0
	end
	refreshLaunchButton()
end))

track(chargeStat:GetPropertyChangedSignal("Value"):Connect(function()
	refreshCharge(true)
end))
track(creditsStat:GetPropertyChangedSignal("Value"):Connect(function()
	refreshCredits(true)
end))
track(bestAltitudeStat:GetPropertyChangedSignal("Value"):Connect(refreshZone))
track(player:GetAttributeChangedSignal("CapacitorTierIndex"):Connect(refreshTier))
track(player:GetAttributeChangedSignal("DataLoaded"):Connect(refreshDataLoaded))
track(hudRoot:GetPropertyChangedSignal("AbsoluteSize"):Connect(onViewportChanged))

local function cleanup()
	if isDestroyed then
		return
	end
	isDestroyed = true
	clearPopups()
	cancelToastFades()
	cancelPulseTweens()
	cancelModalTweens()
	if meterTween then
		meterTween:Cancel()
		meterTween = nil
	end
	if dotPulseTween then
		dotPulseTween:Cancel()
		dotPulseTween = nil
	end
	for _, tween in pairs(popTweens) do
		tween:Cancel()
	end
	table.clear(popTweens)
	for _, conn in ipairs(connections) do
		conn:Disconnect()
	end
	table.clear(connections)
end

script.Destroying:Once(cleanup)
gui.Destroying:Once(cleanup)

-- ===== Initial paint =====
onViewportChanged()
applyLayout()
refreshReducedMotion()
refreshZone()
refreshCharge(false)
refreshCredits(false)
refreshTier()
lastCharge = math.max(0, chargeStat.Value)
lastCredits = math.max(0, creditsStat.Value)

