--!strict
--!optimize 2
--!native

local RunService = game:GetService("RunService")

export type Handle = {
	Enabled: boolean,
	Pause: (Handle) -> (),
	Resume: (Handle) -> (),
	Destroy: (Handle) -> (),
	BindTo: (Handle, Instance) -> (),
	SetPriority: (Handle, number) -> (),
}

type HandleState = {
	fn: (number) -> (),
	priority: number,
	enabled: boolean,
	boundInstance: Instance?,
	boundConnection: RBXScriptConnection?,
	index: number,
}

type FixedHandleState = HandleState & {
	timestep: number,
}

type IntervalHandleState = HandleState & {
	interval: number,
	accumulated: number,
}

type LoopChannelInternal = {
	tasks: { HandleState },
	dirty: boolean,
	activeCount: number,
	connection: RBXScriptConnection?,
	execute: (LoopChannelInternal, number) -> (),
}

type FixedLoopChannelInternal = LoopChannelInternal & {
	accumulated: number,
	maxCatchUp: number,
	execute: (FixedLoopChannelInternal, number) -> (),
}

type IntervalLoopChannelInternal = {
	tasks: { IntervalHandleState },
	dirty: boolean,
	activeCount: number,
	connection: RBXScriptConnection?,
	execute: (IntervalLoopChannelInternal, number) -> (),
}

type HandleInternal = {
	state: HandleState,
	channel: LoopChannelInternal,
}

type IntervalHandleInternal = {
	state: IntervalHandleState,
	channel: IntervalLoopChannelInternal,
}

local POOL_MAX_SIZE = 64
local handlePool = table.create(POOL_MAX_SIZE)
local statePool = table.create(POOL_MAX_SIZE)
local handlePoolSize = 0
local statePoolSize = 0

local HandleMethods = {}

function HandleMethods:Pause()
	local state = self.state
	if state.enabled then
		state.enabled = false
		local ch = self.channel :: any
		local count = ch.activeCount :: number
		ch.activeCount = (count - 1) :: number
		if ch.activeCount == 0 then
			local conn = ch.connection
			if conn then
				conn:Disconnect()
			end
			ch.connection = nil
		end
	end
end

function HandleMethods:Resume()
	local state = self.state
	if not state.enabled then
		state.enabled = true
		local ch = self.channel :: any
		local count = ch.activeCount :: number
		ch.activeCount = (count + 1) :: number
		if not ch.connection then
			ch.connection = RunService.Heartbeat:Connect(function(dt)
				ch:execute(dt)
			end)
		end
	end
end

function HandleMethods:Destroy()
	local state = self.state
	local boundConn = state.boundConnection
	if boundConn then
		boundConn:Disconnect()
		local stateAny: any = state
		stateAny.boundConnection = nil
	end
	
	local ch = self.channel :: any
	local tasks = ch.tasks
	local idx = state.index
	local n = #tasks
	
	if idx > 0 and idx <= n then
		if idx < n then
			local movedTask = tasks[n]
			tasks[idx] = movedTask
			movedTask.index = idx
			ch.dirty = true
		end
		tasks[n] = nil
	end
	
	local count = ch.activeCount :: number
	ch.activeCount = (count - 1) :: number
	if ch.activeCount == 0 then
		local conn = ch.connection
		if conn then
			conn:Disconnect()
		end
		ch.connection = nil
	end
	
	state.enabled = false
	local stateAny: any = state
	stateAny.fn = nil
	stateAny.boundInstance = nil
	
	if statePoolSize < POOL_MAX_SIZE then
		statePoolSize += 1
		statePool[statePoolSize] = state
	end
	
	local selfAny: any = self
	selfAny.state = nil
	selfAny.channel = nil
	
	if handlePoolSize < POOL_MAX_SIZE then
		handlePoolSize += 1
		handlePool[handlePoolSize] = self
	end
end

function HandleMethods:BindTo(instance: Instance)
	local state = self.state
	local boundConn = state.boundConnection
	if boundConn then
		boundConn:Disconnect()
	end
	local stateAny: any = state
	stateAny.boundConnection = nil
	stateAny.boundInstance = instance
	stateAny.boundConnection = instance.Destroying:Once(function()
		self:Destroy()
	end)
end

function HandleMethods:SetPriority(priority: number)
	local state = self.state
	if state.priority ~= priority then
		state.priority = priority
		local ch = self.channel :: any
		ch.dirty = true
	end
end

local HandleMetatable = {
	__index = function(self: any, key: string)
		if key == "Enabled" then
			return self.state.enabled
		end
		return (HandleMethods :: any)[key]
	end
}

local function createHandle(state: HandleState, channel: LoopChannelInternal): Handle
	local handle: any
	if handlePoolSize > 0 then
		handle = handlePool[handlePoolSize]
		handlePoolSize -= 1
	else
		handle = setmetatable({}, HandleMetatable)
	end
	handle.state = state
	handle.channel = channel
	return handle :: Handle
end

local function createIntervalHandle(state: IntervalHandleState, channel: IntervalLoopChannelInternal): Handle
	local handle: any
	if handlePoolSize > 0 then
		handle = handlePool[handlePoolSize]
		handlePoolSize -= 1
	else
		handle = setmetatable({}, HandleMetatable)
	end
	handle.state = state
	handle.channel = channel
	return handle :: Handle
end

local function hybridSort(tasks: { HandleState }, n: number)
	if n <= 1 then 
		return 
	end
	
	if n <= 24 then
		for i = 2, n do
			local current = tasks[i]
			local currentPriority = current.priority
			local j = i - 1
			while j >= 1 and tasks[j].priority < currentPriority do
				tasks[j + 1] = tasks[j]
				j -= 1
			end
			tasks[j + 1] = current
		end
	else
		table.sort(tasks, function(a: HandleState, b: HandleState): boolean
			return a.priority > b.priority
		end)
	end
	
	for i = 1, n do
		tasks[i].index = i
	end
end

local function hybridSortInterval(tasks: { IntervalHandleState }, n: number)
	if n <= 1 then 
		return 
	end
	
	if n <= 24 then
		for i = 2, n do
			local current = tasks[i]
			local currentPriority = current.priority
			local j = i - 1
			while j >= 1 and tasks[j].priority < currentPriority do
				tasks[j + 1] = tasks[j]
				j -= 1
			end
			tasks[j + 1] = current
		end
	else
		table.sort(tasks, function(a: IntervalHandleState, b: IntervalHandleState): boolean
			return a.priority > b.priority
		end)
	end
	
	for i = 1, n do
		tasks[i].index = i
	end
end

local function executeLoopChannel(channel: LoopChannelInternal, dt: number)
	local tasks = channel.tasks
	local n = #tasks
	
	if channel.dirty then
		hybridSort(tasks, n)
		channel.dirty = false
	end
	
	for i = 1, n do
		local task = tasks[i]
		if task.enabled then
			task.fn(dt)
		end
	end
end

local function executeFixedChannel(channel: FixedLoopChannelInternal, dt: number)
	local accumulated = channel.accumulated + dt
	local maxCatchUp = channel.maxCatchUp
	if accumulated > maxCatchUp then
		accumulated = maxCatchUp
	end
	channel.accumulated = accumulated
	
	local tasks = channel.tasks
	local n = #tasks
	
	if channel.dirty then
		hybridSort(tasks, n)
		channel.dirty = false
	end
	
	local timestep = 1/60
	while accumulated >= timestep do
		for i = 1, n do
			local task = tasks[i]
			if task.enabled then
				task.fn((task :: FixedHandleState).timestep)
			end
		end
		accumulated -= timestep
	end
	channel.accumulated = accumulated
end

local function executeIntervalChannel(channel: IntervalLoopChannelInternal, dt: number)
	local tasks = channel.tasks
	local n = #tasks
	
	if channel.dirty then
		hybridSortInterval(tasks, n)
		channel.dirty = false
	end
	
	for i = 1, n do
		local task = tasks[i]
		if task.enabled then
			local acc = task.accumulated + dt
			if acc >= task.interval then
				task.fn(task.interval)
				task.accumulated = acc - task.interval
			else
				task.accumulated = acc
			end
		end
	end
end

local function createRenderChannel()
	local channel = {} :: any
	channel.tasks = table.create(16)
	channel.dirty = false
	channel.activeCount = 0
	channel.connection = nil
	channel.execute = executeLoopChannel
	
	function channel:Add(fn: (number) -> (), priority: number?): Handle
		local state: any
		if statePoolSize > 0 then
			state = statePool[statePoolSize]
			statePoolSize -= 1
		else
			state = {}
		end
		
		local pri = priority or 0
		state.fn = fn
		state.priority = pri
		state.enabled = true
		state.boundInstance = nil
		state.boundConnection = nil
		
		local tasks = self.tasks
		local newIndex = #tasks + 1
		state.index = newIndex
		tasks[newIndex] = state :: HandleState
		
		if pri ~= 0 then
			self.dirty = true
		end
		
		local count = self.activeCount :: number
		self.activeCount = (count + 1) :: number
		
		if not self.connection then
			if RunService:IsClient() then
				self.connection = RunService.RenderStepped:Connect(function(dt)
					self:execute(dt)
				end)
			else
				error("Scheduler.Render can only be used on the client.", 2)
			end
		end
		
		return createHandle(state, self)
	end
	
	return channel :: any
end

local function createHeartbeatChannel()
	local channel = {} :: any
	channel.tasks = table.create(16)
	channel.dirty = false
	channel.activeCount = 0
	channel.connection = nil
	channel.execute = executeLoopChannel
	
	function channel:Add(fn: (number) -> (), priority: number?): Handle
		local state: any
		if statePoolSize > 0 then
			state = statePool[statePoolSize]
			statePoolSize -= 1
		else
			state = {}
		end
		
		local pri = priority or 0
		state.fn = fn
		state.priority = pri
		state.enabled = true
		state.boundInstance = nil
		state.boundConnection = nil
		
		local tasks = self.tasks
		local newIndex = #tasks + 1
		state.index = newIndex
		tasks[newIndex] = state :: HandleState
		
		if pri ~= 0 then
			self.dirty = true
		end
		
		local count = self.activeCount :: number
		self.activeCount = (count + 1) :: number
		
		if not self.connection then
			self.connection = RunService.Heartbeat:Connect(function(dt)
				self:execute(dt)
			end)
		end
		
		return createHandle(state, self)
	end
	
	return channel :: any
end

local function createSteppedChannel()
	local channel = {} :: any
	channel.tasks = table.create(16)
	channel.dirty = false
	channel.activeCount = 0
	channel.connection = nil
	channel.execute = executeLoopChannel
	
	function channel:Add(fn: (number) -> (), priority: number?): Handle
		local state: any
		if statePoolSize > 0 then
			state = statePool[statePoolSize]
			statePoolSize -= 1
		else
			state = {}
		end
		
		local pri = priority or 0
		state.fn = fn
		state.priority = pri
		state.enabled = true
		state.boundInstance = nil
		state.boundConnection = nil
		
		local tasks = self.tasks
		local newIndex = #tasks + 1
		state.index = newIndex
		tasks[newIndex] = state :: HandleState
		
		if pri ~= 0 then
			self.dirty = true
		end
		
		local count = self.activeCount :: number
		self.activeCount = (count + 1) :: number
		
		if not self.connection then
			self.connection = RunService.Stepped:Connect(function(_, dt)
				self:execute(dt)
			end)
		end
		
		return createHandle(state, self)
	end
	
	return channel :: any
end

local function createFixedChannel()
	local channel = {} :: any
	channel.tasks = table.create(16)
	channel.dirty = false
	channel.activeCount = 0
	channel.connection = nil
	channel.accumulated = 0
	channel.maxCatchUp = 0.25
	channel.execute = executeFixedChannel
	
	function channel:Add(fn: (number) -> (), timestep: number): Handle
		local state: any
		if statePoolSize > 0 then
			state = statePool[statePoolSize]
			statePoolSize -= 1
		else
			state = {}
		end
		
		state.fn = fn
		state.priority = 0
		state.enabled = true
		state.boundInstance = nil
		state.boundConnection = nil
		state.timestep = timestep
		
		local tasks = self.tasks
		local newIndex = #tasks + 1
		state.index = newIndex
		tasks[newIndex] = state :: FixedHandleState
		
		local count = self.activeCount :: number
		self.activeCount = (count + 1) :: number
		
		if not self.connection then
			self.connection = RunService.Heartbeat:Connect(function(dt)
				self:execute(dt)
			end)
		end
		
		return createHandle(state, self)
	end
	
	return channel :: any
end

local function createIntervalChannel()
	local channel = {} :: any
	channel.tasks = table.create(16)
	channel.dirty = false
	channel.activeCount = 0
	channel.connection = nil
	channel.execute = executeIntervalChannel
	
	function channel:Add(fn: (number) -> (), intervalSeconds: number): Handle
		local state: any
		if statePoolSize > 0 then
			state = statePool[statePoolSize]
			statePoolSize -= 1
		else
			state = {}
		end
		
		state.fn = fn
		state.priority = 0
		state.enabled = true
		state.boundInstance = nil
		state.boundConnection = nil
		state.interval = intervalSeconds
		state.accumulated = 0
		
		local tasks = self.tasks
		local newIndex = #tasks + 1
		state.index = newIndex
		tasks[newIndex] = state :: IntervalHandleState
		
		local count = self.activeCount :: number
		self.activeCount = (count + 1) :: number
		
		if not self.connection then
			self.connection = RunService.Heartbeat:Connect(function(dt)
				self:execute(dt)
			end)
		end
		
		return createIntervalHandle(state :: IntervalHandleState, self)
	end
	
	return channel :: any
end

local Scheduler = {
	Render = createRenderChannel(),
	Heartbeat = createHeartbeatChannel(),
	Stepped = createSteppedChannel(),
	Fixed = createFixedChannel(),
	Interval = createIntervalChannel(),
}

return Scheduler