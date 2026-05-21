local Utils = {}

-- Collects up to `numItems` items from a generator function, optionally filtered by a predicate.
--
-- @param nextFn       function()→any        Called each attempt to produce a candidate item.
--                                           Should return nil when no item is available.
-- @param numItems     number?               How many matching items to collect. Default: 1.
-- @param maxAttempts  number?               Maximum calls to nextFn before giving up. Default: 1.
-- @param predicateFn  function(any)→bool?   Optional filter; item is accepted when this returns
--                                           true. Receives non-nil items only. Default: accept all.
--
-- @return table|nil  Array of collected items, or nil if none were found within maxAttempts.
function Utils.tryCollect(nextFn, numItems, maxAttempts, predicateFn)
    if not nextFn then return end
    predicateFn = predicateFn or function() return true end
    numItems = numItems or 1
    maxAttempts = maxAttempts or 1
    local attempts = 0
    local num = 0
    local result
    while num < numItems and attempts < maxAttempts do
        attempts = attempts + 1
        local item = nextFn()
        if item and predicateFn(item) then
            num = num + 1
            result = result or {}
            table.insert(result, item)
        end
    end

    return result
end

return Utils