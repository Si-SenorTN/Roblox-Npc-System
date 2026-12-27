--!strict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local NpcService = require(ServerScriptService.ServerPackages.NpcService)
local SpatialGrid = require(ReplicatedStorage.Packages.SpatialGrid)

local NPC_COUNT = 500
local AREA = 500

NpcService.start()

-- Every NPC is kept in this grid by the service
local grid: SpatialGrid.SpatialGrid<NpcService.NpcRecord> = SpatialGrid.new({ CellSize = 50 })
NpcService.setSpatialIndex(grid)

local template =
	Players:CreateHumanoidModelFromDescription(Instance.new("HumanoidDescription"), Enum.HumanoidRigType.R15)
template.Name = "TestRig"

local function randomPoint(): Vector3
	return Vector3.new(math.random(-AREA, AREA), 0, math.random(-AREA, AREA))
end

local function spawnNpc(index: number)
	local npc = NpcService.create(template, {
		SpawnCFrame = CFrame.new(randomPoint() + Vector3.new(0, 5, 0)),
		ThinkHz = 2,
		CustomData = { Name = `Npc{index}` },
		Variant = index % 4,
	})

	npc.Think:Connect(function()
		if npc.MoveTarget == nil and math.random() < 0.5 then
			npc:MoveTo(randomPoint())
		end
	end)

	npc.Died:Connect(function()
		print(`[test] {npc.CustomData.Name} died`)
		task.delay(3, function()
			npc:Destroy()
			spawnNpc(index)
		end)
	end)
end

for index = 1, NPC_COUNT do
	spawnNpc(index)
end

-- Teleport NPC 1 between the center and far away, to check client culling
-- re-checks it immediately
task.spawn(function()
	local far = true
	while true do
		task.wait(4)
		local npc = NpcService.getRecord(1)
		if npc and not npc.IsDead then
			npc:Teleport(CFrame.new(if far then Vector3.new(0, 5, 20) else Vector3.new(900, 5, 900)))
			far = not far
		end
	end
end)

-- Compare the grid against checking every NPC, to catch it falling out of step
task.spawn(function()
	local nearby: { NpcService.NpcRecord } = {}
	while true do
		task.wait(5)
		local center = randomPoint()
		local radius = 150
		local expected = 0
		for _, npc in NpcService.getRecords() do
			local offset = (npc.Position - center) * Vector3.new(1, 0, 1)
			if offset.Magnitude <= radius then
				expected += 1
			end
		end
		local _, count = grid:QueryRadius(center, radius, nearby)
		if count == expected then
			print(`[test] spatial index ok: {count} NPCs within {radius} studs, {grid:Count()} tracked`)
		else
			warn(`[test] spatial index is off: grid found {count}, expected {expected}`)
		end
	end
end)
