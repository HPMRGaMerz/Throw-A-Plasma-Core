--!strict
--[[
	PlasmaFeedbackClient (LocalScript inside StarterGui -> PlasmaHud)
	Step 5 client presentation layer: audio feedback, camera juice and the
	procedural R15 throw animation.

	  Audio  - Pitch-ramping charge clicks driven by leaderstats.Charge increases
	           (pooled voices with an upward glide and a combo/tier pitch ladder),
	           layered plasma burst + heavy sub-bass drop on ThrowEvent, crisp UI
	           clicks on HUD buttons, upgrade chime on successful BuyTierEvent
	           results, golden NEW RECORD fanfare, and a subtle looping sci-fi
	           ambient track with a mute toggle button in the action rail. Every
	           Sound authored in SoundService.PlasmaAudio has a built-in
	           rbxasset:// fallback if its asset fails to load.
	  Camera - Launch FOV punch (+6..+10 scaled by ChargeSpent) on a damped spring,
	           plus a lightweight Perlin micro-shake on launch and a subtle FOV
	           micro-kick on charge clicks. All camera juice is skipped while
	           GuiService.ReducedMotionEnabled is true.
	  Rig    - Procedural R15 throw overlay (wind-up -> release -> follow-through)
	           layered into AnimationConstraint/Motor6D Transform during
	           RunService.PreSimulation. No uploaded animation asset is required,
	           so it works on Avatar Joint Upgrade rigs and Motor6D rigs alike.

	PlasmaEffectsClient owns the orb + atmosphere visuals; camera FOV and camera
	shake are owned here so the two client scripts never fight over FieldOfView.
]]

local ContentProvider = game:GetService("ContentProvider")
local GuiService = game:GetService("GuiService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")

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

local parentGui = script.Parent
if not parentGui or not parentGui:IsA("ScreenGui") then
	error("PlasmaFeedbackClient must be a child of a ScreenGui")
end
local gui = parentGui :: ScreenGui
local hudRoot = gui:WaitForChild("HudRoot") :: Frame
local actionRail = hudRoot:WaitForChild("ActionRail") :: Frame
local helpButton = actionRail:WaitForChild("HelpButton") :: TextButton
local leaderstats = player:WaitForChild("leaderstats")
local chargeStat = leaderstats:WaitForChild("Charge")
if not chargeStat:IsA("IntValue") then
	error("leaderstats.Charge must be an IntValue")
end
local MAX_TIER = #GameConfig.CapacitorTiers

-- ===== Shared lifecycle =====

local connections: { RBXScriptConnection } = {}
local isDestroyed = false

local function track(connection: RBXScriptConnection): RBXScriptConnection
	table.insert(connections, connection)
	return connection
end

-- ===== Audio: SoundService.PlasmaAudio templates + pooled playback =====

local AUDIO_FOLDER_NAME = "PlasmaAudio"
local RUNTIME_FOLDER_NAME = "PlasmaAudioRuntime"
local AMBIENT_VOLUME = 0.2

type FallbackSpec = {
	SoundId: string,
	SpeedMul: number,
	VolumeMul: number,
}

local FALLBACKS: { [string]: FallbackSpec } = {
	ChargeClick = { SoundId = "rbxasset://sounds/electronicpingshort.wav", SpeedMul = 1.35, VolumeMul = 0.55 },
	ThrowBurst = { SoundId = "rbxasset://sounds/impact_explosion_03.mp3", SpeedMul = 1.15, VolumeMul = 0.8 },
	ThrowSubBass = { SoundId = "rbxasset://sounds/bass.wav", SpeedMul = 0.72, VolumeMul = 1.0 },
	UIClick = { SoundId = "rbxasset://sounds/clickfast.wav", SpeedMul = 1.0, VolumeMul = 0.9 },
	UpgradeChime = { SoundId = "rbxasset://sounds/victory.wav", SpeedMul = 1.18, VolumeMul = 0.85 },
	RecordFanfare = { SoundId = "rbxasset://sounds/victory.wav", SpeedMul = 1.0, VolumeMul = 1.0 },
	AmbientLoop = { SoundId = "rbxasset://sounds/action_falling.ogg", SpeedMul = 0.85, VolumeMul = 0.35 },
}

local MAX_VOICES: { [string]: number } = {
	ChargeClick = 6,
	ThrowBurst = 2,
	ThrowSubBass = 2,
	UIClick = 4,
	UpgradeChime = 2,
	RecordFanfare = 1,
}

type VoiceEntry = {
	sound: Sound,
	tween: Tween?,
	startedAt: number,
}

local templates: { [string]: Sound } = {}
local usingFallback: { [string]: boolean } = {}
local pools: { [string]: { VoiceEntry } } = {}
local runtimeFolder: Folder? = nil

local audioFolder = SoundService:FindFirstChild(AUDIO_FOLDER_NAME)
if not audioFolder then
	audioFolder = SoundService:WaitForChild(AUDIO_FOLDER_NAME, 10)
end
if audioFolder then
	for _, child in ipairs(audioFolder:GetChildren()) do
		if child:IsA("Sound") then
			templates[child.Name] = child
		end
	end
end

local muted = false
pcall(function()
	muted = player:GetAttribute("PlasmaAudioMuted") == true
end)

local ambientTemplate: Sound? = templates.AmbientLoop

local function ambientVolume(): number
	local template = ambientTemplate
	if not template then
		return 0
	end
	local fallback = FALLBACKS.AmbientLoop
	local mul = if usingFallback.AmbientLoop and fallback then fallback.VolumeMul else 1
	return AMBIENT_VOLUME * mul
end

local function ambientSpeed(): number
	local fallback = FALLBACKS.AmbientLoop
	if usingFallback.AmbientLoop and fallback then
		return fallback.SpeedMul
	end
	return 1
end

local function getRuntimeFolder(): Folder
	if runtimeFolder and runtimeFolder.Parent then
		return runtimeFolder
	end
	local existing = SoundService:FindFirstChild(RUNTIME_FOLDER_NAME)
	if existing and existing:IsA("Folder") then
		runtimeFolder = existing
		return existing
	end
	local created = Instance.new("Folder")
	created.Name = RUNTIME_FOLDER_NAME
	created.Parent = SoundService
	runtimeFolder = created
	return created
end

type PlayOptions = {
	speed: number?,
	speedEnd: number?,
	speedTime: number?,
	volumeMul: number?,
}

local function acquireVoice(name: string, template: Sound): VoiceEntry
	local pool = pools[name]
	if not pool then
		pool = {}
		pools[name] = pool
	end
	local limit = MAX_VOICES[name] or 2
	local chosen: VoiceEntry? = nil
	local oldestAt = math.huge
	for _, entry in ipairs(pool) do
		if not entry.sound.Playing then
			-- Reuse any idle voice before allocating another pooled instance.
			return entry
		end
		if entry.startedAt < oldestAt then
			oldestAt = entry.startedAt
			chosen = entry
		end
	end
	if #pool < limit then
		local sound = template:Clone()
		sound.Name = name .. "_Voice"
		sound.Playing = false
		sound.Looped = false
		sound.Parent = getRuntimeFolder()
		local entry: VoiceEntry = { sound = sound, tween = nil, startedAt = 0 }
		table.insert(pool, entry)
		return entry
	end
	return chosen :: VoiceEntry
end

local function playSound(name: string, options: PlayOptions?): Sound?
	if muted or isDestroyed then
		return nil
	end
	local template = templates[name]
	if not template then
		return nil
	end
	local entry = acquireVoice(name, template)
	local sound = entry.sound
	if entry.tween then
		entry.tween:Cancel()
		entry.tween = nil
	end
	sound:Stop()
	sound.SoundId = template.SoundId
	local fallback = if usingFallback[name] then FALLBACKS[name] else nil
	local baseSpeed = if fallback then fallback.SpeedMul else 1
	local baseVolumeMul = if fallback then fallback.VolumeMul else 1
	local speed = (if options and options.speed then options.speed else 1) * baseSpeed
	local speedEnd = if options and options.speedEnd then options.speedEnd * baseSpeed else nil
	local volumeMul = if options and options.volumeMul then options.volumeMul else 1
	sound.Volume = math.clamp(template.Volume * baseVolumeMul * volumeMul, 0, 10)
	sound.PlaybackSpeed = speed
	sound.TimePosition = 0
	entry.startedAt = os.clock()
	sound:Play()
	if speedEnd then
		local tweenTime = if options and options.speedTime then options.speedTime else 0.1
		local tween = TweenService:Create(
			sound,
			TweenInfo.new(tweenTime, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{ PlaybackSpeed = speedEnd }
		)
		entry.tween = tween
		tween:Play()
		tween.Completed:Connect(function()
			if entry.tween == tween then
				entry.tween = nil
			end
		end)
	end
	return sound
end

-- Resolve authored asset IDs and swap in the built-in fallback if any Sound failed to load.
task.spawn(function()
	local preloadList: { Instance } = {}
	for _, template in pairs(templates) do
		table.insert(preloadList, template)
	end
	if #preloadList == 0 then
		return
	end
	pcall(function()
		ContentProvider:PreloadAsync(preloadList)
	end)
	if isDestroyed then
		return
	end
	for name, template in pairs(templates) do
		local loaded = false
		pcall(function()
			loaded = template.IsLoaded and template.TimeLength > 0
		end)
		if not loaded then
			local fallback = FALLBACKS[name]
			if fallback then
				usingFallback[name] = true
				template.SoundId = fallback.SoundId
				if name == "AmbientLoop" and not muted then
					template:Stop()
					template.Volume = ambientVolume()
					template.PlaybackSpeed = ambientSpeed()
					template:Play()
				end
			end
		end
	end
end)

local function updateAmbientPlayback()
	local template = ambientTemplate
	if not template then
		return
	end
	if muted then
		template:Stop()
		return
	end
	template.Volume = ambientVolume()
	template.PlaybackSpeed = ambientSpeed()
	if not template.Playing then
		template.TimePosition = 0
		template:Play()
	end
end

task.defer(updateAmbientPlayback)

-- ===== Action-rail audio toggle (mute switch) =====

local audioToggle = helpButton:Clone() :: TextButton
audioToggle.Name = "AudioToggle"
audioToggle.LayoutOrder = 1
audioToggle.Position = UDim2.fromOffset(0, 0)
audioToggle.Size = helpButton.Size

local glyphLabel = audioToggle:FindFirstChild("HelpGlyph", true)
local textLabel = audioToggle:FindFirstChild("HelpLabel", true)
local toggleScale = audioToggle:FindFirstChild("JuiceScale", true)
if glyphLabel and glyphLabel:IsA("TextLabel") then
	glyphLabel.Name = "AudioGlyph"
end
if textLabel and textLabel:IsA("TextLabel") then
	textLabel.Name = "AudioLabel"
end
if not toggleScale or not toggleScale:IsA("UIScale") then
	local createdScale = Instance.new("UIScale")
	createdScale.Name = "JuiceScale"
	createdScale.Scale = 1
	createdScale.Parent = audioToggle
	toggleScale = createdScale
end
local audioGlyph = audioToggle:FindFirstChild("AudioGlyph", true) :: TextLabel?
local audioLabel = audioToggle:FindFirstChild("AudioLabel", true) :: TextLabel?
local toggleScaleObject = toggleScale :: UIScale

local COL_ON = Color3.fromRGB(140, 255, 190)
local COL_OFF = Color3.fromRGB(255, 132, 142)
local COL_GLYPH_ON = Color3.fromRGB(255, 255, 255)
local COL_GLYPH_OFF = Color3.fromRGB(150, 162, 182)

local function refreshAudioToggle()
	if audioGlyph then
		audioGlyph.Text = "SFX"
		audioGlyph.TextSize = 20
		audioGlyph.TextColor3 = if muted then COL_GLYPH_OFF else COL_GLYPH_ON
	end
	if audioLabel then
		audioLabel.Text = if muted then "OFF" else "ON"
		audioLabel.TextColor3 = if muted then COL_OFF else COL_ON
	end
end

refreshAudioToggle()
audioToggle.Parent = actionRail

local toggleScaleTween: Tween? = nil
local function tweenToggleScale(target: number, duration: number)
	if toggleScaleTween then
		toggleScaleTween:Cancel()
	end
	local tween = TweenService:Create(
		toggleScaleObject,
		TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ Scale = target }
	)
	toggleScaleTween = tween
	tween:Play()
end

local toggleHovering = false
local togglePressing = false

track(helpButton:GetPropertyChangedSignal("Size"):Connect(function()
	audioToggle.Size = helpButton.Size
end))

track(audioToggle.MouseEnter:Connect(function()
	toggleHovering = true
	if not togglePressing then
		tweenToggleScale(1.06, 0.12)
	end
end))
track(audioToggle.MouseLeave:Connect(function()
	toggleHovering = false
	if not togglePressing then
		tweenToggleScale(1, 0.14)
	end
end))
track(audioToggle.InputBegan:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		togglePressing = true
		tweenToggleScale(0.92, 0.07)
	end
end))
track(audioToggle.InputEnded:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		togglePressing = false
		tweenToggleScale(if toggleHovering then 1.06 else 1, 0.12)
	end
end))

local function setMuted(value: boolean)
	if muted == value then
		return
	end
	muted = value
	pcall(function()
		player:SetAttribute("PlasmaAudioMuted", muted)
	end)
	refreshAudioToggle()
	updateAmbientPlayback()
end

track(audioToggle.Activated:Connect(function()
	if muted then
		setMuted(false)
		playSound("UIClick", { speed = 1.04, volumeMul = 0.9 })
	else
		playSound("UIClick", { speed = 0.94, volumeMul = 0.8 })
		setMuted(true)
	end
end))

-- ===== Camera juice: damped spring FOV punch + micro-shake =====

local reducedMotion = false
pcall(function()
	reducedMotion = GuiService.ReducedMotionEnabled == true
end)
pcall(function()
	track(GuiService:GetPropertyChangedSignal("ReducedMotionEnabled"):Connect(function()
		local ok, value = pcall(function()
			return GuiService.ReducedMotionEnabled
		end)
		if ok then
			reducedMotion = value == true
		end
	end))
end)

type Spring = { x: number, v: number }

local launchSpring: Spring = { x = 0, v = 0 }
local chargeSpring: Spring = { x = 0, v = 0 }
local LAUNCH_STIFFNESS = 400
local LAUNCH_DAMPING = 28
local CHARGE_STIFFNESS = 676
local CHARGE_DAMPING = 39
local MIN_FOV_PUNCH = 6
local MAX_FOV_PUNCH = 10

local cameraBaseFov: number? = nil
local cameraBaseInstance: Camera? = nil
local shakeTrauma = 0
local shakeTime = 0

local SPRING_SUBSTEPS = 32

local function stepSpring(spring: Spring, stiffness: number, damping: number, dt: number)
	-- Fixed sub-steps keep the damped response consistent across frame rates
	-- (a single explicit Euler step over-damps strong impulses at 60 FPS).
	local h = dt / SPRING_SUBSTEPS
	for _ = 1, SPRING_SUBSTEPS do
		local accel = -stiffness * spring.x - damping * spring.v
		spring.v += accel * h
		spring.x += spring.v * h
	end
end

local function kickChargeCamera(comboCount: number, tierIndex: number)
	if reducedMotion then
		return
	end
	local kick = math.clamp(0.2 + 0.03 * (comboCount - 1) + 0.015 * math.clamp(tierIndex - 1, 0, 7), 0.18, 0.62)
	chargeSpring.v = math.clamp(chargeSpring.v + kick * 59, -90, 90)
end

local function triggerLaunchCamera(chargeSpent: number)
	if reducedMotion then
		return
	end
	local chargeFactor = math.clamp(math.log10(math.max(chargeSpent, 1) + 1) / 4, 0, 1)
	local punch = MIN_FOV_PUNCH + (MAX_FOV_PUNCH - MIN_FOV_PUNCH) * chargeFactor
	launchSpring.v = math.clamp(launchSpring.v + punch * 44, -120, 660)
	shakeTrauma = math.min(1, math.max(shakeTrauma, 0.42 + 0.34 * chargeFactor))
	shakeTime = 0
end

local RENDER_BINDING_NAME = "PlasmaFeedbackClientCamera"

local function onRenderStep(dt: number)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	dt = math.clamp(dt, 0, 0.05)
	if reducedMotion then
		if cameraBaseInstance == camera and cameraBaseFov then
			camera.FieldOfView = cameraBaseFov
		end
		cameraBaseInstance = nil
		cameraBaseFov = nil
		launchSpring.x, launchSpring.v = 0, 0
		chargeSpring.x, chargeSpring.v = 0, 0
		shakeTrauma = 0
		return
	end

	local fovActive = math.abs(launchSpring.x) > 0.001
		or math.abs(launchSpring.v) > 0.01
		or math.abs(chargeSpring.x) > 0.002
		or math.abs(chargeSpring.v) > 0.03
	if fovActive then
		if cameraBaseInstance ~= camera or not cameraBaseFov then
			cameraBaseInstance = camera
			cameraBaseFov = camera.FieldOfView
		end
		stepSpring(launchSpring, LAUNCH_STIFFNESS, LAUNCH_DAMPING, dt)
		stepSpring(chargeSpring, CHARGE_STIFFNESS, CHARGE_DAMPING, dt)
		local offset = math.clamp(launchSpring.x + chargeSpring.x, -3.5, 14)
		camera.FieldOfView = math.clamp((cameraBaseFov :: number) + offset, 50, 110)
	elseif cameraBaseInstance then
		if cameraBaseInstance == camera and cameraBaseFov then
			camera.FieldOfView = cameraBaseFov
		end
		cameraBaseInstance = nil
		cameraBaseFov = nil
		launchSpring.x, launchSpring.v = 0, 0
		chargeSpring.x, chargeSpring.v = 0, 0
	end

	if shakeTrauma > 0.02 then
		shakeTime += dt
		shakeTrauma *= math.exp(-7.0 * dt)
		if shakeTrauma <= 0.02 then
			shakeTrauma = 0
		else
			local intensity = shakeTrauma * shakeTrauma
			local t = shakeTime
			local dx = math.noise(t * 24, 3.7, 0.2) * 0.26 * intensity
			local dy = math.noise(t * 24, 19.2, 0.7) * 0.26 * intensity
			local rx = math.noise(t * 21, 42.0, 0.4) * math.rad(0.55) * intensity
			local ry = math.noise(t * 21, 77.0, 0.9) * math.rad(0.4) * intensity
			local rz = math.noise(t * 20, 5.5, 0.1) * math.rad(0.65) * intensity
			camera.CFrame = camera.CFrame * CFrame.new(dx, dy, 0) * CFrame.Angles(rx, ry, rz)
		end
	end
end

RunService:BindToRenderStep(RENDER_BINDING_NAME, Enum.RenderPriority.Camera.Value + 1, onRenderStep)

-- ===== Procedural R15 throw animation (Transform overlay in PreSimulation) =====
-- Works with Avatar Joint Upgrade rigs (AnimationConstraint) and classic Motor6D rigs.

type JointSlot = {
	joint: Instance,
	axisBasis: CFrame,
	axisBasisInv: CFrame,
}

type Angle = { number }
type Pose = { [string]: Angle }

local THROW_WINDUP_TIME = 0.16
local THROW_RELEASE_TIME = 0.29
local THROW_TOTAL_TIME = 0.52

local WINDUP_POSE: Pose = {
	RightShoulder = { -135, 0, 12 },
	RightElbow = { 95, 0, 0 },
	RightWrist = { 24, 0, 0 },
	Waist = { 8, -24, 4 },
	Neck = { -4, 15, 0 },
	LeftShoulder = { 32, 0, -7 },
	LeftElbow = { 22, 0, 0 },
}
local RELEASE_POSE: Pose = {
	RightShoulder = { 104, 0, 4 },
	RightElbow = { 12, 0, 0 },
	RightWrist = { -22, 0, 0 },
	Waist = { -9, 20, -3 },
	Neck = { 6, -13, 0 },
	LeftShoulder = { -36, 0, -9 },
	LeftElbow = { 38, 0, 0 },
}
local JOINT_NAMES: { [string]: { string } } = {
	RightShoulder = { "RightShoulder", "Right Shoulder" },
	RightElbow = { "RightElbow" },
	RightWrist = { "RightWrist" },
	Waist = { "Waist", "RootJoint", "Root Joint" },
	Neck = { "Neck" },
	LeftShoulder = { "LeftShoulder", "Left Shoulder" },
	LeftElbow = { "LeftElbow" },
}
local POSE_KEYS = { "RightShoulder", "RightElbow", "RightWrist", "Waist", "Neck", "LeftShoulder", "LeftElbow" }
local ZERO_ANGLE: Angle = { 0, 0, 0 }

local throwPreSimConn: RBXScriptConnection? = nil
local throwToken = 0

local function stopThrowAnimation()
	throwToken += 1
	if throwPreSimConn then
		throwPreSimConn:Disconnect()
		throwPreSimConn = nil
	end
end

local function isJointInstance(instance: Instance): boolean
	return instance:IsA("Motor6D") or instance:IsA("AnimationConstraint")
end

local function jointBasis(joint: Instance): CFrame?
	local ok, part0, frame0 = pcall(function()
		if joint:IsA("AnimationConstraint") then
			local attachment0 = (joint :: any).Attachment0
			if not attachment0 then
				return nil :: any, nil :: any
			end
			return attachment0.Parent, attachment0.CFrame
		elseif joint:IsA("Motor6D") then
			local motor = joint :: Motor6D
			return motor.Part0, motor.C0
		end
		return nil :: any, nil :: any
	end)
	if not ok or not part0 or not frame0 or not part0:IsA("BasePart") then
		return nil
	end
	return (part0 :: BasePart).CFrame * (frame0 :: CFrame)
end

local function findJoint(character: Model, names: { string }): Instance?
	for _, name in ipairs(names) do
		local found = character:FindFirstChild(name, true)
		if found and isJointInstance(found) then
			return found
		end
	end
	return nil
end

local function easeOutCubic(t: number): number
	local inv = 1 - t
	return 1 - inv * inv * inv
end

local function easeInQuad(t: number): number
	return t * t
end

local function lerpAngle(from: Angle, to: Angle, alpha: number): Angle
	local inv = 1 - alpha
	return { from[1] * inv + to[1] * alpha, from[2] * inv + to[2] * alpha, from[3] * inv + to[3] * alpha }
end

local function samplePose(elapsed: number): Pose
	local pose: Pose = {}
	if elapsed <= THROW_WINDUP_TIME then
		local alpha = easeOutCubic(math.clamp(elapsed / THROW_WINDUP_TIME, 0, 1))
		for _, key in ipairs(POSE_KEYS) do
			pose[key] = lerpAngle(ZERO_ANGLE, WINDUP_POSE[key], alpha)
		end
	elseif elapsed <= THROW_RELEASE_TIME then
		local alpha = easeInQuad(math.clamp((elapsed - THROW_WINDUP_TIME) / (THROW_RELEASE_TIME - THROW_WINDUP_TIME), 0, 1))
		for _, key in ipairs(POSE_KEYS) do
			pose[key] = lerpAngle(WINDUP_POSE[key], RELEASE_POSE[key], alpha)
		end
	else
		local alpha = easeOutCubic(math.clamp((elapsed - THROW_RELEASE_TIME) / (THROW_TOTAL_TIME - THROW_RELEASE_TIME), 0, 1))
		for _, key in ipairs(POSE_KEYS) do
			pose[key] = lerpAngle(RELEASE_POSE[key], ZERO_ANGLE, alpha)
		end
	end
	return pose
end

local function playThrowAnimation()
	local character = player.Character
	if not character then
		return
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.Health <= 0 then
		return
	end
	local rootPart: BasePart? = nil
	local hrp = character:FindFirstChild("HumanoidRootPart")
	if hrp and hrp:IsA("BasePart") then
		rootPart = hrp
	else
		local torso = character:FindFirstChild("UpperTorso") or character:FindFirstChild("Torso")
		if torso and torso:IsA("BasePart") then
			rootPart = torso
		end
	end
	if not rootPart then
		return
	end

	local charRot = rootPart.CFrame.Rotation
	local charRotInv = charRot:Inverse()

	local activeJoints: { [string]: JointSlot } = {}
	for _, key in ipairs(POSE_KEYS) do
		local names = JOINT_NAMES[key]
		local joint = if names then findJoint(character, names) else nil
		if joint then
			local basis = jointBasis(joint)
			if basis then
				activeJoints[key] = {
					joint = joint,
					axisBasis = basis.Rotation,
					axisBasisInv = basis.Rotation:Inverse(),
				}
			end
		end
	end
	if next(activeJoints) == nil then
		return
	end

	stopThrowAnimation()
	local myToken = throwToken
	local startedAt = os.clock()

	local function applyPose(elapsed: number)
		local pose = samplePose(elapsed)
		for key, slot in pairs(activeJoints) do
			local angles = pose[key]
			if angles and slot.joint.Parent then
				local localRot = CFrame.Angles(math.rad(angles[1]), math.rad(angles[2]), math.rad(angles[3]))
				local worldRot = charRot * localRot * charRotInv
				local offset = slot.axisBasisInv * worldRot * slot.axisBasis
				local ok = pcall(function()
					(slot.joint :: any).Transform = offset * (slot.joint :: any).Transform
				end)
				if not ok then
					if myToken == throwToken then
						stopThrowAnimation()
					end
					return
				end
			end
		end
	end

	applyPose(0)
	if myToken ~= throwToken then
		return
	end

	throwPreSimConn = RunService.PreSimulation:Connect(function()
		if myToken ~= throwToken or isDestroyed then
			return
		end
		if player.Character ~= character or (humanoid and humanoid.Health <= 0) then
			stopThrowAnimation()
			return
		end
		local elapsed = os.clock() - startedAt
		if elapsed >= THROW_TOTAL_TIME then
			stopThrowAnimation()
			return
		end
		applyPose(elapsed)
	end)
end

track(player.CharacterAdded:Connect(function()
	stopThrowAnimation()
end))

-- ===== UI click hook (all GuiButtons under the HUD) =====

local hookedButtons: { [GuiButton]: boolean } = {}

local function hookButton(instance: Instance)
	if not instance:IsA("GuiButton") then
		return
	end
	if instance == audioToggle or instance.Name == "AudioToggle" then
		return
	end
	if hookedButtons[instance] then
		return
	end
	hookedButtons[instance] = true
	track(instance.Activated:Connect(function()
		playSound("UIClick", { speed = 0.95 + math.random() * 0.1, volumeMul = 0.85 })
	end))
end

for _, descendant in ipairs(gui:GetDescendants()) do
	hookButton(descendant)
end
track(gui.DescendantAdded:Connect(hookButton))

-- ===== Charge clicks: pitch ladder + micro FOV kick =====

local combo = 0
local lastChargeClickAt = -math.huge
local chargePitch = 0.95

local function onChargeIncreased()
	local now = os.clock()
	if now - lastChargeClickAt > 2.4 then
		combo = 0
		chargePitch = 0.95
	end
	lastChargeClickAt = now
	combo = math.min(combo + 1, 16)

	local rawTier = player:GetAttribute("CapacitorTierIndex")
	local tierIndex = if type(rawTier) == "number" and rawTier == rawTier then math.clamp(math.floor(rawTier), 1, MAX_TIER) else 1
	local tierBoost = 0.022 * math.clamp(tierIndex - 1, 0, 7)
	local targetPitch = math.clamp(0.95 + 0.05 * (combo - 1) + tierBoost, 0.85, 2.1)
	local startPitch = math.min(chargePitch, targetPitch)
	chargePitch = targetPitch
	local volumeMul = math.clamp(0.8 + 0.03 * (combo - 1), 0.8, 1.15)

	playSound("ChargeClick", {
		speed = startPitch,
		speedEnd = targetPitch * 1.045,
		speedTime = 0.085,
		volumeMul = volumeMul,
	})
	kickChargeCamera(combo, tierIndex)
end

local lastChargeValue = chargeStat.Value
local chargeClicksReady = false

local function armChargeClicks()
	lastChargeValue = chargeStat.Value
	chargeClicksReady = true
end

if player:GetAttribute("DataLoaded") == true then
	task.defer(armChargeClicks)
else
	track(player:GetAttributeChangedSignal("DataLoaded"):Connect(function()
		if player:GetAttribute("DataLoaded") ~= true then
			chargeClicksReady = false
			return
		end
		-- Queued property-changed callbacks from applyData flush before this delay, so the
		-- saved Charge restored on join never fires a charge click.
		task.delay(0.3, function()
			if isDestroyed then
				return
			end
			if player:GetAttribute("DataLoaded") == true then
				armChargeClicks()
			end
		end)
	end))
end

track(chargeStat:GetPropertyChangedSignal("Value"):Connect(function()
	local newValue = chargeStat.Value
	local delta = newValue - lastChargeValue
	lastChargeValue = newValue
	if delta <= 0 then
		if newValue == 0 then
			combo = 0
			lastChargeClickAt = -math.huge
			chargePitch = 0.95
		end
		return
	end
	if not chargeClicksReady or player:GetAttribute("DataLoaded") ~= true then
		return
	end
	onChargeIncreased()
end))

-- ===== Throw + purchase events =====

local function onThrowResult(payload: unknown)
	if isDestroyed or type(payload) ~= "table" then
		return
	end
	local result: any = payload
	local altitude = result.Altitude
	if type(altitude) ~= "number" or altitude ~= altitude or altitude < 0 then
		return
	end
	local chargeSpent = result.ChargeSpent
	if type(chargeSpent) ~= "number" or chargeSpent ~= chargeSpent or chargeSpent < 0 then
		chargeSpent = 0
	end
	local chargeFactor = math.clamp(math.log10(math.max(chargeSpent, 1) + 1) / 4, 0, 1)

	-- Layered launch: plasma burst + heavy sub-bass drop, scaled slightly by Charge spent.
	playSound("ThrowBurst", {
		speed = 0.98 + 0.05 * chargeFactor,
		volumeMul = 0.82 + 0.18 * chargeFactor,
	})
	playSound("ThrowSubBass", {
		speed = 0.94 + 0.08 * chargeFactor,
		volumeMul = 0.88 + 0.12 * chargeFactor,
	})

	if result.NewRecord == true then
		task.delay(0.14, function()
			if isDestroyed then
				return
			end
			playSound("RecordFanfare", { speed = 1.0, volumeMul = 0.95 })
		end)
	end

	triggerLaunchCamera(chargeSpent)
	playThrowAnimation()
end

track(ThrowEvent.OnClientEvent:Connect(onThrowResult))

track(BuyTierEvent.OnClientEvent:Connect(function(payload: unknown)
	if type(payload) ~= "table" then
		return
	end
	local result: any = payload
	if result.Success == true then
		playSound("UpgradeChime", { volumeMul = 0.95 })
	end
end))

-- ===== Cleanup =====

local function cleanup()
	if isDestroyed then
		return
	end
	isDestroyed = true
	stopThrowAnimation()
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BINDING_NAME)
	end)
	for _, connection in ipairs(connections) do
		connection:Disconnect()
	end
	table.clear(connections)
	if toggleScaleTween then
		toggleScaleTween:Cancel()
		toggleScaleTween = nil
	end
	local template = ambientTemplate
	if template then
		template:Stop()
		template.Volume = AMBIENT_VOLUME
		template.PlaybackSpeed = 1
	end
	for _, pool in pairs(pools) do
		for _, entry in ipairs(pool) do
			if entry.tween then
				entry.tween:Cancel()
				entry.tween = nil
			end
			entry.sound:Stop()
		end
	end
	table.clear(pools)
	if runtimeFolder then
		runtimeFolder:Destroy()
		runtimeFolder = nil
	end
end

script.Destroying:Once(cleanup)
gui.Destroying:Once(cleanup)
