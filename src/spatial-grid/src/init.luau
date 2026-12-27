--!strict
-- Sparse spatial hash grid: answers "what is near this point" without looking
-- at everything. Plain Luau with no dependencies, so it runs on the server,
-- on the client and in tests.
--
-- Space is cut into cells of CellSize studs and each item sits in the cell
-- its position falls in. Only cells that hold something exist, so empty space
-- costs nothing and the world can be any size. Callers never see the cells,
-- they ask for a radius and get items back.
--
--	local SpatialGrid = require(ReplicatedStorage.Packages.SpatialGrid)
--
--	local grid = SpatialGrid.new({ CellSize = 40 })
--	grid:Insert(unit, position)
--	grid:Move(unit, newPosition)      -- whenever it moves
--	grid:Remove(unit)                 -- when it's gone
--
--	local nearby = {}
--	local _, count = grid:QueryRadius(hero.Position, 40, nearby)
--	local enemy, distance = grid:Nearest(hero.Position, 60, isEnemy)
--
-- Items can be anything usable as a table key: records, Players, Instances,
-- ids. Each item is a point, it has no size of its own.
--
-- CELL SIZE
--	About the radius you query most. Much smaller and a query walks many cells, much
--	larger and it checks many items that turn out to be too far away.
--
-- 2D AND 3D
--	By default height is ignored everywhere: items are bucketed by X and Z, and distances
--	are horizontal. Right for anything that lives on the ground. Is3D = true buckets and
--	measures on all three axes, for flying things or floors stacked on each other.
--
-- COST
--	Move only does real work when the item crosses into another cell. A query looks at
--	the cells its radius touches, or at every occupied cell when that is fewer, so a huge
--	radius is never worse than checking every item once.

-- Cells per axis on each side of the origin. Positions further out than
-- OFFSET * CellSize share the outermost cell: slower there, still correct.
local OFFSET = 65536
local SPAN = OFFSET * 2
-- Emptied cell arrays kept around for reuse
local MAX_POOLED_CELLS = 256

local HORIZONTAL = Vector3.new(1, 0, 1)

local KNOWN_KEYS: { [string]: boolean } = {
	CellSize = true,
	Is3D = true,
}

export type Config = {
	-- Studs per cell. About the radius you query most.
	CellSize: number,
	-- Bucket and measure on all three axes. Default false, height is ignored.
	Is3D: boolean?,
}

-- Returns true to keep the item. Must not change the grid.
export type Filter<T> = (item: T) -> boolean

export type SpatialGrid<T> = {
	CellSize: number,
	Is3D: boolean,

	-- Adds the item, or moves it if it's already in the grid.
	Insert: (self: SpatialGrid<T>, item: T, position: Vector3) -> (),
	-- Updates the item's position. Adds it if it isn't in the grid.
	Move: (self: SpatialGrid<T>, item: T, position: Vector3) -> (),
	-- Does nothing if the item isn't in the grid.
	Remove: (self: SpatialGrid<T>, item: T) -> (),
	Has: (self: SpatialGrid<T>, item: T) -> boolean,
	-- The position the item was last given.
	GetPosition: (self: SpatialGrid<T>, item: T) -> Vector3?,
	-- How many items are in the grid.
	Count: (self: SpatialGrid<T>) -> number,
	-- Every item within `radius` of `position`, in no particular order.
	-- Returns the array and how many it holds. Pass `out` to reuse an array
	-- between calls instead of making a new one, it is cleared first.
	QueryRadius: (
		self: SpatialGrid<T>,
		position: Vector3,
		radius: number,
		out: { T }?,
		filter: Filter<T>?
	) -> ({ T }, number),
	-- The closest item within `maxRadius` and its distance, or nil.
	Nearest: (self: SpatialGrid<T>, position: Vector3, maxRadius: number, filter: Filter<T>?) -> (T?, number?),
	-- Removes every item.
	Clear: (self: SpatialGrid<T>) -> (),
}

type Cell = { any }

type Internal = {
	CellSize: number,
	Is3D: boolean,
	-- 1 / CellSize
	_inverse: number,
	-- Zeroes the axes that distances ignore
	_mask: Vector3,
	-- Occupied cells by packed cell coordinates
	_cells: { [number]: Cell },
	_cellCount: number,
	-- Per item: the key of its cell, its index in that cell, its position
	_keys: { [any]: number },
	_slots: { [any]: number },
	_positions: { [any]: Vector3 },
	_count: number,
	_pool: { Cell },
}

local SpatialGrid = {}

local Methods = {}
local Meta = { __index = Methods }

-- Lists of cells a query is looking at. Borrowed per call instead of shared,
-- so a filter that runs its own query doesn't overwrite the one in progress.
local scratchLists: { { Cell } } = {}

local function borrowList(): { Cell }
	return table.remove(scratchLists) or {}
end

local function returnList(list: { Cell })
	table.clear(list)
	table.insert(scratchLists, list)
end

local function cellCoord(value: number, inverse: number): number
	return math.clamp(math.floor(value * inverse), -OFFSET, OFFSET - 1)
end

-- Cell coordinates packed into one number. Three axes of 17 bits fit a double
-- exactly.
local function keyOf(self: Internal, position: Vector3): number
	local inverse = self._inverse
	local key = cellCoord(position.X, inverse) + OFFSET
	if self.Is3D then
		key = key * SPAN + cellCoord(position.Y, inverse) + OFFSET
	end
	return key * SPAN + cellCoord(position.Z, inverse) + OFFSET
end

local function addToCell(self: Internal, item: any, key: number)
	local cell = self._cells[key]
	if cell == nil then
		cell = table.remove(self._pool) or {}
		self._cells[key] = cell
		self._cellCount += 1
	end
	local slot = #cell + 1
	cell[slot] = item
	self._keys[item] = key
	self._slots[item] = slot
end

local function removeFromCell(self: Internal, item: any, key: number)
	local cell = self._cells[key]
	local slot = self._slots[item]
	local lastSlot = #cell

	-- Swap remove
	local last = cell[lastSlot]
	cell[slot] = last
	self._slots[last] = slot
	cell[lastSlot] = nil

	if lastSlot == 1 then
		self._cells[key] = nil
		self._cellCount -= 1
		if #self._pool < MAX_POOLED_CELLS then
			table.insert(self._pool, cell)
		end
	end
end

-- Writes every occupied cell the sphere can touch into `into`, returns how many.
local function cellsInRange(self: Internal, position: Vector3, radius: number, into: { Cell }): number
	local cells = self._cells
	local inverse = self._inverse
	local is3D = self.Is3D

	local minX = cellCoord(position.X - radius, inverse)
	local maxX = cellCoord(position.X + radius, inverse)
	local minZ = cellCoord(position.Z - radius, inverse)
	local maxZ = cellCoord(position.Z + radius, inverse)
	local minY, maxY = 0, 0
	if is3D then
		minY = cellCoord(position.Y - radius, inverse)
		maxY = cellCoord(position.Y + radius, inverse)
	end

	local count = 0

	-- A range wider than the cells that exist is cheaper to answer by walking
	-- those cells
	if (maxX - minX + 1) * (maxY - minY + 1) * (maxZ - minZ + 1) > self._cellCount then
		for _, cell in cells do
			count += 1
			into[count] = cell
		end
		return count
	end

	for cx = minX, maxX do
		local xKey = cx + OFFSET
		for cy = minY, maxY do
			local rowKey = if is3D then (xKey * SPAN + cy + OFFSET) * SPAN else xKey * SPAN
			for cz = minZ, maxZ do
				local cell = cells[rowKey + cz + OFFSET]
				if cell then
					count += 1
					into[count] = cell
				end
			end
		end
	end
	return count
end

local function checkQuery(position: Vector3, radius: number, filter: Filter<any>?)
	assert(typeof(position) == "Vector3", "position must be a Vector3")
	assert(typeof(radius) == "number" and radius >= 0, "radius must be a non-negative number")
	assert(filter == nil or typeof(filter) == "function", "filter must be a function or nil")
end

function Methods.Move(self: Internal, item: any, position: Vector3)
	assert(item ~= nil, "item can't be nil")
	assert(typeof(position) == "Vector3", "position must be a Vector3")
	if position ~= position then
		error("position can't contain NaN", 2)
	end

	local key = keyOf(self, position)
	local oldKey = self._keys[item]
	if oldKey ~= key then
		if oldKey == nil then
			self._count += 1
		else
			removeFromCell(self, item, oldKey)
		end
		addToCell(self, item, key)
	end
	self._positions[item] = position
end

Methods.Insert = Methods.Move

function Methods.Remove(self: Internal, item: any)
	local key = self._keys[item]
	if key == nil then
		return
	end
	removeFromCell(self, item, key)
	self._keys[item] = nil
	self._slots[item] = nil
	self._positions[item] = nil
	self._count -= 1
end

function Methods.Has(self: Internal, item: any): boolean
	return self._keys[item] ~= nil
end

function Methods.GetPosition(self: Internal, item: any): Vector3?
	return self._positions[item]
end

function Methods.Count(self: Internal): number
	return self._count
end

function Methods.QueryRadius(
	self: Internal,
	position: Vector3,
	radius: number,
	out: { any }?,
	filter: Filter<any>?
): ({ any }, number)
	checkQuery(position, radius, filter)
	assert(out == nil or typeof(out) == "table", "out must be a table or nil")

	local results: { any } = out or {}
	table.clear(results)

	local positions = self._positions
	local mask = self._mask
	local radiusSquared = radius * radius
	local count = 0

	local cells = borrowList()
	for index = 1, cellsInRange(self, position, radius, cells) do
		for _, item in cells[index] do
			local offset = (positions[item] - position) * mask
			if offset:Dot(offset) <= radiusSquared and (filter == nil or filter(item)) then
				count += 1
				results[count] = item
			end
		end
	end
	returnList(cells)

	return results, count
end

function Methods.Nearest(self: Internal, position: Vector3, maxRadius: number, filter: Filter<any>?): (any?, number?)
	checkQuery(position, maxRadius, filter)

	local positions = self._positions
	local mask = self._mask
	local best: any = nil
	local bestSquared = maxRadius * maxRadius

	local cells = borrowList()
	for index = 1, cellsInRange(self, position, maxRadius, cells) do
		for _, item in cells[index] do
			local offset = (positions[item] - position) * mask
			local distanceSquared = offset:Dot(offset)
			if
				distanceSquared <= bestSquared
				and (best == nil or distanceSquared < bestSquared)
				and (filter == nil or filter(item))
			then
				best = item
				bestSquared = distanceSquared
			end
		end
	end
	returnList(cells)

	if best == nil then
		return nil, nil
	end
	return best, math.sqrt(bestSquared)
end

function Methods.Clear(self: Internal)
	table.clear(self._cells)
	table.clear(self._keys)
	table.clear(self._slots)
	table.clear(self._positions)
	self._cellCount = 0
	self._count = 0
end

function SpatialGrid.new<T>(config: Config): SpatialGrid<T>
	assert(typeof(config) == "table", "config must be a table")
	for key in config :: { [any]: any } do
		assert(KNOWN_KEYS[key], `Unknown SpatialGrid config key "{tostring(key)}"`)
	end

	local cellSize = config.CellSize
	assert(
		typeof(cellSize) == "number" and cellSize > 0 and cellSize < math.huge,
		"Config.CellSize must be a positive number"
	)
	local is3D = if config.Is3D == nil then false else config.Is3D
	assert(typeof(is3D) == "boolean", "Config.Is3D must be a boolean")

	local self: Internal = {
		CellSize = cellSize,
		Is3D = is3D,
		_inverse = 1 / cellSize,
		_mask = if is3D then Vector3.one else HORIZONTAL,
		_cells = {},
		_cellCount = 0,
		_keys = {},
		_slots = {},
		_positions = {},
		_count = 0,
		_pool = {},
	}
	return setmetatable(self, Meta) :: any
end

return SpatialGrid
