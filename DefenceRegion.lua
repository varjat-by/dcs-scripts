local type = type
local table = table
local timer = _G["timer"]
local Group = _G["Group"]

--[[
DefenceRegion — reactive area-defence controller
=================================================

Manages a pool of spawned defender squads that respond when the region
is alerted (via DefenceRegion:trigger()). Once the alert window expires
the defenders are gradually despawned.

Lifecycle
---------
1.  Create the region with DefenceRegion.new(cfg).
2.  Call region:trigger() whenever a threat is detected inside the area.
    - Repeated calls while the region is already active simply extend the
      alert window; they do NOT spawn duplicate waves.
3.  After the alert window closes, defenders are despawned one-by-one,
    separated by cfg.despawnDelay seconds.

State machine
-------------
                ┌──────────────────────────────────────────────┐
                │                                              │
   trigger() ──►│  ACTIVE  (timerId set)                       │
                │  • spawnFuncId ticks, adding squads every    │
                │    spawnDelay seconds until maxNumDefenders  │
                │    is reached                                 │
                │                                              │
                │  trigger() extends alertEndTime              │
                └───────────── alertEndTime reached ───────────┘
                                       │
                               timer() callback
                               (timerId = nil)
                                       │
                               INACTIVE (no timerId)
                               • despawnFuncId ticks, removing
                                 one squad every despawnDelay s

Configuration (cfg) fields
--------------------------
Required:
  spawnPoints       table  – Array of vec2 {x, y} positions. Each spawn
                             call picks one at random.
  spawnSquad        func   – function(point) → groupData
                             Called to materialise one squad. Must return a
                             table containing at least { name, groupId } so
                             the region can track and later destroy the group.
                             groupId should be the numeric DCS group ID.

Optional (defaults shown):
  maxNumDefenders  10     – Hard cap on simultaneously active defender squads.
  spawnDelay        1      – Seconds between successive spawn calls (≥ 1).
  despawnDelay      1      – Seconds between successive despawn calls (≥ 1).
  alertDuration     60     – Seconds after the last trigger() call before the
                             alert ends and despawning begins.
  despawnSquad      func   – function(group) – called to remove a Group object.
                             Defaults to group:destroy().

Returns
-------
A DefenceRegion instance with the public methods listed below.

Methods
-------
  region:trigger()    – Alert the region. Starts/extends the active window.
  region:isActive()   – Returns true while the alert timer is running.
  region:refresh()    – Prune dead defenders and restart spawning if below cap.
                        Must be called periodically during an active alert to
                        replace squads lost in combat. No-op when inactive.

Example 1 – minimal setup with a custom spawn function
------------------------------------------------------
    local function spawnInfantry(point)
        -- mist.dynAdd returns { name = <string>, groupId = <number> }
        return mist.dynAdd({
            country = "Russia",
            category = "GROUND_UNIT",
            name = "SQUAD_" .. timer.getTime(),
            units = {
                { type = "Soldier AK",  x = point.x,     y = point.y,     heading = 0 },
                { type = "Soldier AK",  x = point.x + 4, y = point.y,     heading = 0 },
                { type = "Soldier RPG", x = point.x,     y = point.y + 4, heading = 0 },
            }
        })
    end

    local myRegion = DefenceRegion.new({
        spawnPoints = {
            { x = -5000, y = 10000 },
            { x = -5200, y = 10300 },
        },
        spawnSquad = spawnInfantry,
    })

    -- Alert the region from a Spotter callback:
    redSpotter:onDetect(function(data)
        if not myRegion:isActive() then
            trigger.action.outText("Threat detected – defenders mobilising!", 10)
        end
        myRegion:trigger()
    end)

Example 2 – tuned parameters
-----------------------------
    local fortifiedRegion = DefenceRegion.new({
        spawnPoints       = spawnPointsTable,   -- pre-computed vec2 array
        spawnSquad        = spawnManpadAt,       -- returns { name, groupId }
        maxNumDefenders  = 5,
        spawnDelay        = 15,    -- one squad every 15 s
        despawnDelay      = 30,    -- one squad removed every 30 s after alert ends
        alertDuration     = 180,   -- 3-minute alert window
        despawnSquad      = function(group)
            -- Custom removal: order retreat then destroy after 60 s
            group:getController():pushTask({ id = "ReturnToBase" })
            timer.scheduleFunction(function() group:destroy() end, nil,
                timer.getTime() + 60)
        end,
    })

Example 3 – triggering from a zone-entry check
-----------------------------------------------
    timer.scheduleFunction(function(_, time)
        local unitsInZone = mist.getUnitsInZones({"Blue"}, {"AlarmZone"}, "sphere")
        if #unitsInZone > 0 then
            fortifiedRegion:trigger()
        end
        return time + 5   -- re-check every 5 seconds
    end, nil, timer.getTime() + 5)
]]

local DefenceRegion = {}
local DefenceRegionMT = { __index = DefenceRegion }

--- Creates a new DefenceRegion.
-- @param cfg configuration table – see module header for full field list.
-- @return DefenceRegion instance
function DefenceRegion.new(cfg)
    local config = {}
    do
        config.spawnPoints = cfg.spawnPoints
        assert(
            type(config.spawnPoints) == "table" and #config.spawnPoints > 0,
            "DefenceRegion: spawnPoints must be a table of at least 1 point"
        )
        config.maxNumDefenders = cfg.maxNumDefenders or 10
        assert(
            type(config.maxNumDefenders) == "number" and config.maxNumDefenders > 0,
            "DefenceRegion: maxNumDefenders must be a positive number"
        )
        config.spawnDelay = cfg.spawnDelay or 1
        assert(
            type(config.spawnDelay) == "number" and config.spawnDelay > 0,
            "DefenceRegion: spawnDelay must be a positive number"
        )
        config.despawnDelay = cfg.despawnDelay or 1
        assert(
            type(config.despawnDelay) == "number" and config.despawnDelay > 0,
            "DefenceRegion: despawnDelay must be a positive number"
        )
        config.alertDuration = cfg.alertDuration or 60
        assert(
            type(config.alertDuration) == "number" and config.alertDuration > 0,
            "DefenceRegion: alertDuration must be a positive number"
        )
        config.spawnSquad = cfg.spawnSquad
        assert(type(config.spawnSquad) == "function",
            "DefenceRegion: spawnSquad must be a function"
        )
        config.despawnSquad = cfg.despawnSquad or function(group) group:destroy() end
        assert(type(config.despawnSquad) == "function",
            "DefenceRegion: despawnSquad must be a function"
        )
    end

    local self = setmetatable({
        config = config,
        defenders = {},
        timerId = nil,
        spawnFuncId = nil,
        despawnFuncId = nil
    }, DefenceRegionMT)

    return self
end

--- Alerts the region, starting (or extending) the active defence window.
-- Cancels any pending despawn, resets the alert countdown, and begins
-- spawning squads if not already doing so.
function DefenceRegion:trigger()
    -- cancel pending despawn
    if self.despawnFuncId then
        timer.removeFunction(self.despawnFuncId)
        self.despawnFuncId = nil
    end

    local alertEnd = timer.getTime() + self.config.alertDuration
    if not self.timerId then -- start countdown timer
        self.timerId = timer.scheduleFunction(DefenceRegion.timer, self, alertEnd)
        self.spawnFuncId = timer.scheduleFunction(DefenceRegion.spawn, self, timer.getTime() + self.config.spawnDelay)
    else -- update countdown timer. do not reschedule spawn
        timer.setFunctionTime(self.timerId, alertEnd)
    end
end

--- Internal timer callback – fires when the alert window expires.
-- Stops further spawning and schedules the despawn sequence.
-- @local
function DefenceRegion.timer(self, _)
    self.timerId = nil

    -- cancel pending spawn
    if self.spawnFuncId then
        timer.removeFunction(self.spawnFuncId)
        self.spawnFuncId = nil
    end

    -- schedule despawn
    if #self.defenders > 0 then
        self.despawnFuncId = timer.scheduleFunction(
            DefenceRegion.despawn,
            self,
            timer.getTime() + self.config.despawnDelay
        )
    end
end

--- Internal scheduled callback – spawns one squad per invocation until
-- maxNumDefenders is reached or the region becomes inactive.
-- @local
function DefenceRegion.spawn(self, time)
    -- No longer active, stop spawn
    if not self:isActive() then
        self.spawnFuncId = nil
        return nil
    end

    if #self.defenders < self.config.maxNumDefenders then
        local spawnPoint = self.config.spawnPoints[math.random(1, #self.config.spawnPoints)]
        local groupData = self.config.spawnSquad(spawnPoint)
        if groupData and groupData.name and groupData.groupId then
            table.insert(self.defenders, { name = groupData.name, groupId = groupData.groupId })
        end
    end

    if #self.defenders < self.config.maxNumDefenders then -- need more squads, reschedule
        return time + self.config.spawnDelay
    end

    -- all squads were spawned
    self.spawnFuncId = nil
    return nil
end

--- Internal scheduled callback – removes one squad per invocation until
-- the defenders table is empty.
-- @local
function DefenceRegion.despawn(self, time)
    if #self.defenders == 0 then
        self.despawnFuncId = nil
        return nil
    end

    local groupData = table.remove(self.defenders)
    local group = Group.getByName(groupData.name)
    if group
        and group:isExist()
        and group:getID() == groupData.groupId
    then
        self.config.despawnSquad(group)
    end

    if #self.defenders == 0 then
        -- no more squads, drop func id
        self.despawnFuncId = nil
        return nil
    end

    -- reschedule despawn
    return time + self.config.despawnDelay
end

--- Returns whether the region is currently in an active alert.
-- @return boolean  true while the alert timer is running (defenders may
--                  still be spawning or fully deployed).
function DefenceRegion:isActive()
    return self.timerId ~= nil
end

--- Prunes dead defenders from the tracking table and restarts the spawn
-- loop if the live count has fallen below maxNumDefenders.
-- Call this periodically during an active alert (e.g. every few seconds)
-- to replace squads that were destroyed in combat. Has no effect when the
-- region is inactive.
function DefenceRegion:refresh()
    if not self:isActive() then return end
    local liveDefenders = {}
    for _, groupData in pairs(self.defenders) do
        local group = Group.getByName(groupData.name)
        if group
            and group:isExist()
            and group:getID() == groupData.groupId
        then
            table.insert(liveDefenders, groupData)
        end
    end
    self.defenders = liveDefenders
    if #self.defenders < self.config.maxNumDefenders and not self.spawnFuncId then
        self.spawnFuncId = timer.scheduleFunction(DefenceRegion.spawn, self, timer.getTime() + self.config.spawnDelay)
    end
end

return DefenceRegion
