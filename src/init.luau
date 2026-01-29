--!strict

local Scheduler = require(script.Scheduler)

export type Handle = Scheduler.Handle

return table.freeze(Scheduler)