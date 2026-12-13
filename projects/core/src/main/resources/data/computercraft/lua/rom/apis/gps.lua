-- SPDX-FileCopyrightText: 2017 Daniel Ratcliffe
--
-- SPDX-License-Identifier: LicenseRef-CCPL

--[[- Use [modems][`modem`] to locate the position of the current turtle or
computers.

This works by listening to other computers (called GPS hosts) that already
know their position, and send it every two seconds. It finds the distance to
those computers (with [`modem_message`]), and uses that to derive its position
from theirs (with a process known as
[trilateration](https://en.wikipedia.org/wiki/Trilateration)). It sends
nothing itself, so it works as far away as the hosts can be heard.

A computer which stays put is found exactly. One which moves while it
listens hears each host from somewhere else: once it has heard each host twice,
it works out how it is moving too, which finds it again if it goes steadily in
a straight line. Otherwise it is found less well, and [`gps.locate`] says how
far off it may be.

Hosts far apart from each other (and at different heights) give the best
positions. Hosts close together and far away, as on one satellite, are all in
much the same direction: a computer which stays put is still found exactly, but
one which moves may be off by hundreds of blocks, as a block's difference in a
distance then means many blocks across. Hosts all at one height can't say
whether the computer is above or below them. Cells which say where they are can
help with both: see [`gps.locate`]'s third argument.

@module gps
@since 1.31
@see gps_setup
]]

local expect = dofile("rom/modules/main/cc/expect.lua").expect
local solver = dofile("rom/modules/main/cc/internal/locate.lua")

--- The channel which GPS hosts send their positions on.
CHANNEL_GPS = 65534

-- How often hosts send their positions, in seconds, and how long after a host was heard it must be heard again to say
-- whether we've moved since: two modems of one host are heard at once.
local INTERVAL, AGAIN = 2, 0.5

--- Tries to retrieve the computer or turtles own location.
--
-- It listens for GPS hosts until it knows where it is (or the time is up, when
-- it gives the best it knows). Hosts send their positions every two seconds,
-- each at its own time. Once a host is heard again as far away as before, the
-- computer knows it stays put, and where: that takes two to four seconds. One
-- which moves listens until it has heard each host twice, to work out how it
-- is moving, which takes up to four seconds (or six, the first time, where the
-- hosts' packets wait for their way through the terrain to be worked out).
--
-- If the time is up before any host was heard twice (as it is with a timeout
-- of two seconds or less), nothing says whether the computer moved: it's taken
-- to have stayed put, and with fewer than three hosts heard there's no
-- position at all. Hosts need not be heard at once: a timeout of at least five
-- seconds is best.
--
-- Cells of a cellular network can say where they are too (see `celld`). With
-- `cells`, those this computer hears count as well as the hosts, if it's a
-- phone or listens for cells (`cell on`): the cells of its own network and its
-- partners', or any if that's not enough. That finds a computer where too few
-- hosts are heard, tells which side of hosts at one height it's on, and finds a
-- computer on the move far better than one satellite's hosts do alone. The
-- phone hears the cells all the time, so a computer which stays put knows
-- where it is as soon as one of its network's cells, or a host, is heard again.
--
-- @tparam[opt=5] number timeout The maximum time in seconds taken to establish our
-- position.
-- @tparam[opt=false] boolean debug Print debugging messages
-- @tparam[opt=false] boolean cells Also use the cells around which say where
-- they are.
-- @treturn[1] number This computer's `x` position.
-- @treturn[1] number This computer's `y` position.
-- @treturn[1] number This computer's `z` position.
-- @treturn[1] number How far off that position may be, in blocks: 0 if it is
-- exact, as it is for a computer which doesn't move.
-- @treturn[2] nil If the position could not be established.
function locate(_nTimeout, _bDebug, _bCells)
    expect(1, _nTimeout, "number", "nil")
    expect(2, _bDebug, "boolean", "nil")
    expect(3, _bCells, "boolean", "nil")
    -- Let command computers use their magic fourth-wall-breaking special abilities
    if commands then
        local x, y, z = commands.getBlockPosition()
        return x, y, z, 0
    end

    -- Find a modem
    local sModemSide = nil
    for _, sSide in ipairs(rs.getSides()) do
        if peripheral.getType(sSide) == "modem" and peripheral.call(sSide, "isWireless") then
            sModemSide = sSide
            break
        end
    end

    if sModemSide == nil then
        if _bDebug then
            print("No wireless modem attached")
        end
        return nil
    end

    if _bDebug then
        print("Finding position...")
    end

    -- Open GPS channel to listen for hosts
    local modem = peripheral.wrap(sModemSide)
    local bCloseChannel = false
    if not modem.isOpen(CHANNEL_GPS) then
        modem.open(CHANNEL_GPS)
        bCloseChannel = true
    end

    -- Listen to the hosts. Each fix is a host's position, how far away it was, and when: all of them count, as a host
    -- heard twice says how we're moving. Anyone can make up hosts, as many as they like: only the first few count, and
    -- only so many fixes, the newest, so working out where we are never takes too long.
    local MAX_HOSTS, MAX_FIXES = 32, 256
    local tFixes, tHosts, nHosts = {}, {}, 0
    local x, y, z, nError, tOne, tOther, bStale
    local nStart = os.clock()

    -- The cells around which say where they are, and how far away each was lately, if we were asked to use them and
    -- this computer listens for cells.
    local function cells()
        if not _bCells then return nil end
        local tNet = net
        if type(tNet) ~= "table" or type(tNet.cell) ~= "table" or type(tNet.cell.fixes) ~= "function" then return nil end
        local bOk, tList = pcall(tNet.cell.fixes)
        if bOk and type(tList) == "table" then return tList end
        return nil
    end

    -- Work out where we are from what we've heard: the newest answer knows the most. Cells whose system information
    -- checked out count with the hosts. The others, which anyone could fake, only if that's not enough, and only
    -- once we've heard all we're likely to (`bLast`): a host not heard yet may be all that's missing.
    local function solve(bLast)
        bStale = false
        local tList, nNow = {}, os.clock()
        for i, tHeard in ipairs(tFixes) do
            tList[i] = { x = tHeard.x, y = tHeard.y, z = tHeard.z, distance = tHeard.distance, age = nNow - tHeard.time }
        end
        local tCells, tOthers = cells(), {}
        for _, tFix in ipairs(tCells or {}) do
            if type(tFix) == "table" then
                if tFix.verified == true then tList[#tList + 1] = tFix else tOthers[#tOthers + 1] = tFix end
            end
        end
        local nX, nY, nZ, nOff = solver.locate(tList)
        if not nX and bLast and #tOthers > 0 then
            for _, tFix in ipairs(tOthers) do tList[#tList + 1] = tFix end
            nX, nY, nZ, nOff = solver.locate(tList)
        end
        if nX then
            x, y, z, nError = nX, nY, nZ, nOff
        elseif nY == "ambiguous" then
            -- What we made of less no longer holds.
            x, y, z, nError = nil, nil, nil, nil
            tOne, tOther = nZ, nOff
        end
    end

    --[[ Whether we've moved. A place heard again as far away as before says we stood still; further or nearer, that
    we moved. Until one is heard again, we can't tell: distances heard from somewhere else each can still seem to
    agree on where we are, far from it, if the hosts are close together and far away. ]]
    local bMoved, bStood = false, false
    local function same(nOne, nOther) return math.abs(nOne - nOther) <= 1e-6 end

    -- What the cells say of that, between each one's newest fix and the one before (a while before: a phone measures
    -- the cell it's using more often than that): that we moved, and that we stood still (if the newest is from since
    -- we started listening). Also how many fixes they gave.
    local function watch_cells()
        local tCells = cells()
        if not tCells then return false, false, 0 end
        local tPlaces, nElapsed = {}, os.clock() - nStart
        for _, tFix in ipairs(tCells) do
            if type(tFix) == "table" and type(tFix.age) == "number" and type(tFix.distance) == "number" then
                local sKey = tostring(tFix.x) .. "," .. tostring(tFix.y) .. "," .. tostring(tFix.z)
                local tPlace = tPlaces[sKey]
                if not tPlace then
                    tPlace = {}
                    tPlaces[sKey] = tPlace
                end
                tPlace[#tPlace + 1] = tFix
            end
        end
        local bCellMoved, bCellStood = false, false
        for _, tPlace in pairs(tPlaces) do
            local tNewest, tBefore
            for _, tFix in ipairs(tPlace) do
                if not tNewest or tFix.age < tNewest.age then tNewest = tFix end
            end
            for _, tFix in ipairs(tPlace) do
                if tFix.age - tNewest.age >= AGAIN and (not tBefore or tFix.age < tBefore.age) then tBefore = tFix end
            end
            if tBefore then
                if not same(tNewest.distance, tBefore.distance) then
                    bCellMoved = true
                elseif tNewest.age <= nElapsed then
                    bCellStood = true
                end
            end
        end
        return bCellMoved, bCellStood, #tCells
    end

    -- Whether each host has been heard twice, so we know how we're moving, and waiting longer won't say more. A host
    -- heard once which has missed its turn since isn't waited for. It takes three hosts to say where we are, unless
    -- there are cells too.
    local function heard_twice(nNow)
        local nTwice = 0
        for _, tHost in pairs(tHosts) do
            if tHost.count >= 2 then
                nTwice = nTwice + 1
            elseif nNow - tHost.time <= INTERVAL + 1 then
                return false
            end
        end
        return nTwice >= (_bCells and 1 or 3)
    end

    --[[ See whether we know where we are yet, working it out only when that may let us stop, as it takes a while for a
    computer on the move: once we know we're standing still (and again for each new host, which may be what we
    needed), and once each host has been heard twice. Without hosts, a while after we started, from the cells alone. ]]
    local bTriedStill, bTriedTwice, bTriedCells = false, false, false
    local function check(bNewHost)
        local nNow = os.clock()
        local bCellMoved, bCellStood, nCells = watch_cells()
        if (bStood or bCellStood) and not (bMoved or bCellMoved) and (bNewHost or not bTriedStill) then
            bTriedStill = true
            solve(false)
            if x and nError <= 1 then return true end
        end
        if heard_twice(nNow) and (bNewHost or not bTriedTwice) then
            bTriedTwice = true
            if bStale or not x then solve(true) end
            if x then return true end
        end
        if nCells > 0 and nHosts == 0 and nNow - nStart >= INTERVAL + 0.5 and not bTriedCells then
            bTriedCells = true
            solve(true)
            if x then return true end
        end
        return false
    end

    local timeout = os.startTimer(_nTimeout or 5)
    -- Cells are heard by the phone, behind our back: look at what it has every so often.
    local tick = _bCells and os.startTimer(0.5) or nil
    while true do
        local e, p1, p2, p3, p4, p5 = os.pullEvent()
        if e == "modem_message" then
            local sSide, sChannel, sReplyChannel, tMessage, nDistance = p1, p2, p3, p4, p5
            if sSide == sModemSide and sChannel == CHANNEL_GPS and sReplyChannel == CHANNEL_GPS and type(nDistance) == "number"
                and type(tMessage) == "table" and #tMessage == 3 and tonumber(tMessage[1]) and tonumber(tMessage[2]) and tonumber(tMessage[3]) then
                local tFix = {
                    x = tonumber(tMessage[1]), y = tonumber(tMessage[2]), z = tonumber(tMessage[3]),
                    distance = nDistance, time = os.clock(),
                }
                local sKey = tFix.x .. "," .. tFix.y .. "," .. tFix.z
                local tHost = tHosts[sKey]
                local bNewHost = not tHost and nHosts < MAX_HOSTS
                if bNewHost then
                    tHost = { count = 0 }
                    tHosts[sKey] = tHost
                    nHosts = nHosts + 1
                end
                if tHost then
                    if _bDebug then
                        print(tFix.distance .. " metres from " .. tFix.x .. "," .. tFix.y .. "," .. tFix.z)
                    end
                    tFixes[#tFixes + 1] = tFix
                    if #tFixes > MAX_FIXES then table.remove(tFixes, 1) end

                    -- Heard again, a while after (and not twice at once, by two modems): have we moved?
                    if tHost.count > 0 and tFix.time - tHost.time >= AGAIN then
                        if same(tFix.distance, tHost.distance) then bStood = true else bMoved = true end
                    end
                    if tHost.count == 0 or tFix.time - tHost.time >= AGAIN then
                        tHost.count, tHost.distance, tHost.time = tHost.count + 1, tFix.distance, tFix.time
                    end

                    bStale = true
                    if check(bNewHost) then break end
                end
            end

        elseif e == "timer" then
            local timer = p1
            if timer == timeout then
                -- We received a timeout. What we heard since we last worked it out counts too, and so do the cells,
                -- if we heard nothing.
                if bStale or (not x and _bCells) then solve(true) end
                break
            elseif timer == tick then
                if check(false) then break end
                tick = os.startTimer(0.5)
            end

        end
    end
    if tick then os.cancelTimer(tick) end

    -- Close the channel, if we opened one
    if bCloseChannel then
        modem.close(CHANNEL_GPS)
    end

    os.cancelTimer(timeout)

    if _bDebug and _bCells then
        local tCells, tSeen, nSeen = cells(), {}, 0
        for _, tFix in ipairs(tCells or {}) do
            local sKey = type(tFix) == "table" and tostring(tFix.x) .. "," .. tostring(tFix.y) .. "," .. tostring(tFix.z)
            if sKey and not tSeen[sKey] then tSeen[sKey], nSeen = true, nSeen + 1 end
        end
        if tCells then
            print(nSeen .. " cells around say where they are")
        else
            print("This computer isn't listening for cells")
        end
    end

    -- Return the response
    if x then
        if _bDebug then
            if nError == math.huge then
                print("Position is " .. x .. "," .. y .. "," .. z .. ", but it may be far off: the hosts say little about one direction")
            elseif nError > 0 then
                print("Position is " .. x .. "," .. y .. "," .. z .. ", within " .. nError .. " metres")
            else
                print("Position is " .. x .. "," .. y .. "," .. z)
            end
        end
        return x, y, z, nError
    elseif tOne and tOther then
        if _bDebug then
            print("Ambiguous position")
            print("Could be " .. tOne[1] .. "," .. tOne[2] .. "," .. tOne[3] .. " or " .. tOther[1] .. "," .. tOther[2] .. "," .. tOther[3])
        end
        return nil
    else
        if _bDebug then
            print("Could not determine position")
        end
        return nil
    end
end
