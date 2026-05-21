local pairs = pairs
local land = _G["land"]
local timer = _G["timer"]
local world = _G["world"]
local coalition = _G["coalition"]
local Object = _G["Object"]
local Group = _G["Group"]

--- Spotter — periodic line-of-sight enemy detection for ground units.
--
-- A `Spotter` instance manages a set of friendly ground groups that
-- periodically scan a spherical volume around themselves and invoke
-- registered callbacks for every enemy unit that is visible (line-of-sight).
--
-- Detection is spread across frames: on each tick one spotter group is
-- checked in round-robin order, so CPU cost scales with `observePeriod`
-- rather than the total number of groups.
--
-- ## Quick-start
--
--     local Spotter = dofile(lfs.writedir() .. "Scripts/lib/spotter.lua")
--
--     -- Fire a trigger whenever a RED unit is spotted by any BLUE ground group.
--     local sp = Spotter.new({
--         side         = coalition.side.BLUE,
--         targetSide   = coalition.side.RED,
--         radius       = 2000,   -- metres
--         observePeriod = 2,     -- seconds between ticks
--     })
--
--     sp:onDetect(function(event)
--         trigger.action.outText(
--             "Spotted group " .. event.groupId ..
--             " (unit: " .. event.detectedUnit:getName() .. ")",
--             10
--         )
--     end)
--
-- ## Custom spotter groups
--
-- By default every living BLUE (or RED) **ground** group acts as a spotter.
-- Pass `getSpotterGroups` to restrict detection to specific groups:
--
--     local sp = Spotter.new({
--         side       = coalition.side.BLUE,
--         radius     = 5000,
--         getSpotterGroups = function(side)
--             -- Only the dedicated JTAC groups act as spotters.
--             local jtac = Group.getByName("JTAC-1")
--             return jtac and jtac:isExist() and { jtac } or {}
--         end,
--     })
--
-- ## Detection event table
--
-- Every callback registered with `onDetect` receives a single table:
--
--     {
--         groupId      = <number>,   -- ID of the detected group
--         detectedUnit = <Unit>,     -- the specific unit that was seen
--         spotterUnit  = <Unit>,     -- the spotter unit that detected it
--     }
--
-- @module Spotter

--- @type Spotter
local Spotter = {
    --- Returns all living ground groups for `side`.
    -- This is the default `getSpotterGroups` implementation used when none
    -- is supplied to `Spotter.new`.
    -- @tparam number side A `coalition.side` constant.
    -- @treturn table Array of `Group` objects.
    getAllGroundGroups = function(side)
        local groups = {}
        local all = coalition.getGroups(side, Group.Category.GROUND)
        for _, group in pairs(all) do
            if group:isExist() then
                table.insert(groups, group)
            end
        end
        return groups
    end
}
local SpotterMT = { __index = Spotter }

--- Create a new Spotter instance.
--
-- The internal timer starts immediately: the first scan runs after
-- `cfg.observePeriod` seconds.
--
-- @tparam table cfg Configuration table.
-- @tparam number cfg.side
--   Coalition whose ground units act as spotters (`coalition.side.BLUE`,
--   `coalition.side.RED`, etc.). **Required.**
-- @tparam[opt] number cfg.targetSide
--   If set, only units belonging to this coalition trigger detection
--   callbacks. `nil` means any non-friendly unit is reported.
--   Must differ from `cfg.side`.
-- @tparam[opt=1] number cfg.observePeriod
--   Seconds between consecutive spot ticks. One spotter group is checked
--   per tick; lower values increase responsiveness at the cost of CPU.
-- @tparam[opt=1000] number cfg.radius
--   Radius in metres of the spherical detection volume centred on each
--   spotter unit.
-- @tparam[opt=Spotter.getAllGroundGroups] function cfg.getSpotterGroups
--   `function(side) -> table` that returns the array of `Group` objects to
--   use as spotters. Re-evaluated every full round-robin cycle.
-- @treturn Spotter
function Spotter.new(cfg)
    local config = {}
    do
        config.side = cfg.side
        assert(
            type(config.side) == "number",
            "Spotter: side must be a coalition.side value (number)"
        )
        config.targetSide = cfg.targetSide
        assert(
            config.targetSide == nil or type(config.targetSide) == "number",
            "Spotter: targetSide must be a coalition.side value (number) or nil"
        )
        assert(
            config.targetSide == nil or config.targetSide ~= config.side,
            "Spotter: targetSide must differ from side"
        )
        config.observePeriod = cfg.observePeriod or 1
        assert(
            type(config.observePeriod) == "number" and config.observePeriod > 0,
            "Spotter: observePeriod must be a positive number"
        )
        config.radius = cfg.radius or 1000
        assert(
            type(config.radius) == "number" and config.radius > 0,
            "Spotter: radius must be a positive number"
        )
        config.getSpotterGroups = cfg.getSpotterGroups or Spotter.getAllGroundGroups
        assert(
            type(config.getSpotterGroups) == "function",
            "Spotter: getSpotterGroups must be a function"
        )
    end
    local self = setmetatable({
        config = config,
        groups = {},
        index = 0, -- to enumerate groups
        detectedGroups = {},
        onDetectHandlers = {},
        volume = {
            id = world.VolumeType.SPHERE,
            params = { point = nil, radius = config.radius }
        }
    }, SpotterMT)

    timer.scheduleFunction(function(_, time)
            self:spot()
            return time + config.observePeriod
        end,
        nil,
        timer.getTime() + config.observePeriod
    )

    return self
end

--- Run one detection tick (called automatically by the internal timer).
--
-- Selects the next spotter group in round-robin order, places a sphere
-- volume around its first living unit, and calls every registered
-- `onDetect` handler for each enemy unit within that sphere that has an
-- unobstructed line of sight.
--
-- You do not normally need to call this directly.
function Spotter:spot()
    if self.index <= 0 then
        self.groups = self.config.getSpotterGroups(self.config.side)
        self.index = #self.groups
    end
    if self.index == 0 then return end -- no spotters

    local spotterGroup = self.groups[self.index]
    self.index = self.index - 1

    if not spotterGroup or not spotterGroup:isExist() then return end

    local spotterUnit
    for _, unit in pairs(spotterGroup:getUnits()) do
        if unit:isExist() then
            spotterUnit = unit
            break
        end
    end
    if not spotterUnit then return end

    self.volume.params.point = spotterUnit:getPoint()

    world.searchObjects(Object.Category.UNIT, self.volume, function(detectedUnit)
        local detectedUnitCoalition = detectedUnit:getCoalition()
        -- if friendly coalition
        if detectedUnitCoalition == self.config.side then return true end
        -- if target coalition
        local targetSide = self.config.targetSide
        if targetSide and detectedUnitCoalition ~= targetSide then return true end
        -- if on line of sight
        if not land.isVisible(spotterUnit:getPoint(), detectedUnit:getPoint()) then return true end
        local detectedGroup = detectedUnit:getGroup()
        -- if group exists. TODO: check if it really need to do
        if not detectedGroup then return true end
        local groupId = detectedGroup:getID()
        for _, fn in pairs(self.onDetectHandlers) do
            fn({
                groupId      = groupId,
                detectedUnit = detectedUnit,
                spotterUnit  = spotterUnit
            })
        end
        return true
    end)
end

--- Register a callback invoked whenever an enemy unit is detected.
--
-- Multiple handlers may be registered; all are called for every detection
-- event. The callback receives a single table:
--
--     {
--         groupId      = <number>,  -- ID of the detected unit's group
--         detectedUnit = <Unit>,    -- the unit that was spotted
--         spotterUnit  = <Unit>,    -- the spotter that saw it
--     }
--
-- Example — mark detected positions on the map:
--
--     sp:onDetect(function(event)
--         local pos = event.detectedUnit:getPoint()
--         trigger.action.circleToAll(
--             -1, 999, pos, 200,
--             {r=1,g=0,b=0,a=1}, {r=1,g=0,b=0,a=0.2}, 1, true
--         )
--     end)
--
-- @tparam function fn Callback `function(event)` to register.
function Spotter:onDetect(fn)
    table.insert(self.onDetectHandlers, fn)
end

return Spotter
