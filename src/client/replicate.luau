local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Config = require(ReplicatedStorage.Shared.config)
local Snapshots = require(ReplicatedStorage.Shared.snapshots)
local Events = require(ReplicatedStorage.Events.client)
local InterpolationBuffer = require(script.Parent.interpolationBuffer)
local ClientRig = require(ReplicatedStorage.Shared.rigs.createCharacter)
local Networkables = require(ReplicatedStorage.Shared.makeNetworkable)

export type PlayerEntry = {
	snapshot: Snapshots.SnapshotInstance,
	character: Model?,
	customRig: Model?,
	lastCFrame: CFrame?,
}

local idMap = {} :: { [number]: PlayerEntry }
local playerIdMap = {} :: { [Player]: number }

local player = Players.LocalPlayer
local initializedPlayers = {} :: { [Player]: boolean }
local characters = {} :: { [Player]: Model }
local playerTickRates = {} :: { [number]: number }

local bufferTracker = InterpolationBuffer(Config.MIN_BUFFER, Config.MAX_BUFFER, 0.1)

local networkedCFrame = nil
local playerNetworkId = 300

-- Handle tick rate changes from server
Events.TickRateChanged.On(function(data)
	playerTickRates[data.id] = data.tickRate
end)

-- Handle incoming CFrame data from server
Events.ServerReplicateCFrame.On(function(serverData)
	local serverTimeStamps = serverData.timeStamps
	for id, serverTime in serverTimeStamps do
		bufferTracker.RegisterPacket(id, serverTime, playerTickRates[id] or Config.TICK_RATE)
	end

	local CFrames = serverData.CFrames

	for id, networkableCFrame in CFrames do
		local entry = idMap[id]
		if not entry then
			continue
		end

		-- Use the server's timestamp for this specific player, not the current client time.
		-- This preserves the timing information needed for accurate interpolation.
		local serverTime = serverTimeStamps[id]
		if not serverTime then
			continue
		end

		-- Since CFrames are received in the networkable format, decode them to actual CFrames.
		-- This is done efficiently using CFrame.new's quaternion overload.
		entry.snapshot:PushAt(serverTime, Networkables.DecodeCFrame(networkableCFrame))
	end
end)

-- Set up character for replication (called when character loads)
local function SetupCharacter(targetPlayer: Player, character: Model, id: number)
	local entry = idMap[id]
	if not entry then
		return
	end

	local humanoidRootPart = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not humanoidRootPart then
		return
	end

	-- For other players, we control their HRP position
	if targetPlayer ~= player then
		humanoidRootPart.Anchored = false
	end

	characters[targetPlayer] = character
	entry.character = character

	-- If custom characters are enabled and this is another player, create a custom rig
	if Config.ENABLE_CUSTOM_CHARACTERS and targetPlayer ~= player then
		if entry.customRig then
			entry.customRig:Destroy()
		end
		local rig = ClientRig(targetPlayer)
		entry.customRig = rig.Model
		rig.Model.Name = `{targetPlayer.Name}_CustomRig`

		-- Hide the original character since we're using a custom rig
		for _, part in character:GetDescendants() do
			if part:IsA("BasePart") then
				part.Transparency = 1
			end
		end
	end

	-- Store initial CFrame
	entry.lastCFrame = humanoidRootPart.CFrame

	-- Listen for character removal (death/respawn)
	local humanoid = character:FindFirstChild("Humanoid") :: Humanoid?
	if humanoid then
		humanoid.Died:Once(function()
			-- Clean up custom rig on death
			if entry.customRig then
				entry.customRig:Destroy()
				entry.customRig = nil
			end
		end)
	end
end

-- Handle character removal (cleanup before respawn)
local function OnCharacterRemoving(targetPlayer: Player, character: Model)
	local id = playerIdMap[targetPlayer]
	if not id then
		return
	end

	local entry = idMap[id]
	if not entry then
		return
	end

	entry.character = nil
	characters[targetPlayer] = nil

	-- Clean up custom rig
	if entry.customRig then
		entry.customRig:Destroy()
		entry.customRig = nil
	end
end

-- Initialize a player (called when InitializePlayer event is received)
local function PlayerAdded(targetPlayer: Player, id: number)
	if initializedPlayers[targetPlayer] then
		warn("Player already initialized", targetPlayer)
		return
	end

	-- Track local player's network ID
	if targetPlayer == player then
		playerNetworkId = id
	end

	initializedPlayers[targetPlayer] = true
	playerIdMap[targetPlayer] = id

	local registeredSnapshots = Snapshots.RegisterPlayer(targetPlayer)

	local initialRenderTime = Networkables.EncodeTime(
		workspace:GetServerTimeNow() - bufferTracker.GetBuffer(id, playerTickRates[id] or Config.TICK_RATE)
	)

	-- Wait for character to load
	local character = targetPlayer.Character or targetPlayer.CharacterAdded:Wait()
	local humanoidRootPart = character:WaitForChild("HumanoidRootPart", 10) :: BasePart?
	if not humanoidRootPart then
		warn("HumanoidRootPart not found for player", targetPlayer)
		return
	end

	local initialCFrame = humanoidRootPart.CFrame
	registeredSnapshots:PushAt(initialRenderTime, initialCFrame)

	idMap[id] = {
		snapshot = registeredSnapshots,
		character = character,
		customRig = nil,
		lastCFrame = initialCFrame,
	}
	networkedCFrame = Networkables.MakeNetworkable(initialCFrame)

	-- Set up the character for replication
	SetupCharacter(targetPlayer, character, id)

	-- Listen for character respawns
	targetPlayer.CharacterAdded:Connect(function(newCharacter)
		local hrp = newCharacter:WaitForChild("HumanoidRootPart", 10) :: BasePart?
		if hrp then
			SetupCharacter(targetPlayer, newCharacter, id)
		end
	end)

	targetPlayer.CharacterRemoving:Connect(function(removingCharacter)
		OnCharacterRemoving(targetPlayer, removingCharacter)
	end)
end

-- Clean up when a player leaves
local function PlayerRemoved(leavingPlayer: Player)
	local id = playerIdMap[leavingPlayer]
	if not id then
		return
	end

	local entry = idMap[id]
	if entry then
		-- Clean up snapshot
		if entry.snapshot then
			entry.snapshot:Destroy()
		end

		-- Clean up custom rig
		if entry.customRig then
			entry.customRig:Destroy()
		end

		idMap[id] = nil
	end

	-- Clean up tracking maps
	playerIdMap[leavingPlayer] = nil
	initializedPlayers[leavingPlayer] = nil
	characters[leavingPlayer] = nil
	playerTickRates[id] = nil

	-- Clean up snapshots module
	Snapshots.DeregisterPlayer(leavingPlayer)
end

-- Handle InitializePlayer event (new player joined)
Events.InitializePlayer.On(function(data)
	local playerInstance = Players:FindFirstChild(data.player) :: Player?
	if playerInstance then
		PlayerAdded(playerInstance, data.id)
	end
end)

-- Handle InitializeExistingPlayers event (received when we join)
Events.InitializeExistingPlayers.On(function(data)
	for _, playerData in data do
		local playerInstance = Players:FindFirstChild(playerData.player) :: Player?
		if playerInstance then
			PlayerAdded(playerInstance, playerData.id)
		end
	end
end)

-- Listen for players leaving
Players.PlayerRemoving:Connect(PlayerRemoved)

-- Track last sent data for movement detection
local lastSent = os.clock()
local lastSentCFrame = CFrame.new()

-- Render loop: interpolate and apply CFrames to other players
RunService.PreRender:Connect(function(deltaTime: number)
	local globalServerTime = workspace:GetServerTimeNow()

	for id, entry in idMap do
		-- Skip local player - we don't interpolate ourselves
		if entry.character == player.Character then
			continue
		end

		-- Determine which model to move (custom rig or actual character)
		local targetModel = if Config.ENABLE_CUSTOM_CHARACTERS and entry.customRig
			then entry.customRig
			else entry.character

		if not targetModel then
			continue
		end

		local HRP = targetModel:FindFirstChild("HumanoidRootPart")
		if not HRP or not HRP:IsA("BasePart") then
			continue
		end

		-- Calculate the target render time using the dynamic interpolation buffer.
		-- GetBuffer returns latency + deviationMargin + recoveryMargin for smooth playback.
		local targetRenderTime = Networkables.EncodeTime(
			globalServerTime - bufferTracker.GetBuffer(id, playerTickRates[id] or Config.TICK_RATE)
		)

		local targetCFrame = entry.snapshot:GetAt(targetRenderTime)
		if targetCFrame then
			entry.lastCFrame = targetCFrame

			-- Only move if not welded to something else (e.g., being carried)
			if HRP.AssemblyRootPart == HRP then
				-- Apply with smoothing if configured
				if Config.RENDER_LERP_FACTOR > 0 then
					local alpha = math.min(deltaTime * Config.RENDER_LERP_FACTOR, 1)
					HRP.CFrame = HRP.CFrame:Lerp(targetCFrame, alpha)
				else
					HRP.CFrame = targetCFrame
				end
			end
		end
	end
end)

-- Send loop: transmit local player's CFrame to server
RunService.PostSimulation:Connect(function()
	if os.clock() - lastSent < (playerTickRates[playerNetworkId] or Config.TICK_RATE) then
		return
	end
	lastSent = os.clock()

	if not player.Character then
		return
	end

	local HRP = player.Character:FindFirstChild("HumanoidRootPart")
	if not HRP or not HRP:IsA("BasePart") then
		return
	end

	local currentCFrame = HRP.CFrame

	-- Check if player moved enough to warrant sending an update
	local positionChanged = (lastSentCFrame.Position - currentCFrame.Position).Magnitude >= 0.1
	local rotationChanged = not lastSentCFrame.Rotation:FuzzyEq(currentCFrame.Rotation, 0.1)
	local changed = positionChanged or rotationChanged

	lastSentCFrame = currentCFrame

	-- Send networkable CFrame (nil if no movement to save bandwidth)
	local networkable = if changed then Networkables.MakeNetworkable(currentCFrame) else nil :: any
	Events.ClientReplicateCFrame.Fire({
		timeStamp = Networkables.EncodeTime(workspace:GetServerTimeNow()),
		CFrame = networkable,
	})
end)

-- Public API for debugger and other modules
return {
	idMap = idMap,
	playerIdMap = playerIdMap,
	playerTickRates = playerTickRates,
	BufferTracker = bufferTracker,

	-- Get all currently tracked network IDs
	GetAllNetworkIds = function(): { number }
		local ids = {}
		for id, _ in idMap do
			table.insert(ids, id)
		end
		return ids
	end,

	-- Get the local player's network ID
	GetLocalNetworkId = function(): number
		return playerNetworkId
	end,

	-- Get a player's entry by their network ID
	GetPlayerEntry = function(id: number): PlayerEntry?
		return idMap[id]
	end,

	-- Get the interpolated CFrame for a player at a specific time
	GetCFrameAt = function(id: number, time: number): CFrame?
		local entry = idMap[id]
		if not entry then
			return nil
		end
		return entry.snapshot:GetAt(time)
	end,

	-- Get the latest CFrame for a player
	GetLatestCFrame = function(id: number): CFrame?
		local entry = idMap[id]
		if not entry then
			return nil
		end
		local latest = entry.snapshot:GetLatest()
		return if latest then latest.CFrame else nil
	end,
}
