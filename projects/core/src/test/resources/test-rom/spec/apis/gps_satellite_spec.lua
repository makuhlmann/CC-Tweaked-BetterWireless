-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[ gps.locate under one satellite: four hosts a few blocks apart, hundreds of blocks away, each sending every two
seconds at its own time. Seen from the ground they're all in much the same direction, so a block's difference in a
distance means many blocks across: a computer on the move, which hears each host from somewhere else, was put hundreds
of blocks off, and said it was exact. ]]

describe("GPS under one satellite", function()
    local fake_computer = require "support.fake_computer"
    local yield = require "support.yield"
    local TICK = 0.05

    local function apart(a, b) return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 + (a[3] - b[3]) ^ 2) end

    -- Satellites: one with hosts at different heights, and one with all four at one height.
    local function satellite(layout, centre)
        local hosts = {}
        for i, p in ipairs(layout) do hosts[i] = { p[1] + centre[1], p[2] + centre[2], p[3] + centre[3] } end
        return hosts
    end
    local tetra = { { 0, 0, 0 }, { 8, 0, 0 }, { 0, 0, 8 }, { 4, 6, 4 } }
    local flat = { { 0, 0, 0 }, { 10, 0, 0 }, { 0, 0, 10 }, { 10, 0, 10 } }
    local here = { 100.5, 70, -40.5 }
    local slant, low = { 700, 600, 400 }, { 2500, 600, 1500 }
    local cells = { { 400, 90, 100 }, { -200, 64, 300 }, { 50, 120, -500 } }

    --[[ One call of gps.locate, on a computer which is at `path(t)` at each moment.

    Hosts send every two seconds, each from its own moment. `options.cold` is the longest a host's first packet waits
    for its link to be traced, and `options.jitter` how far a fix may be from before the tick it's heard in.
    `options.cells` are cells the computer's phone has heard every two seconds for the last ten, which gps.locate is
    asked to use unless `options.ignore_cells`. Returns what gps.locate did, when, and where the computer then was. ]]
    local function locate(hosts, path, options)
        local result, took
        local computer = fake_computer.make_computer(1, function(env)
            result = table.pack(env.gps.locate(options.timeout, false, options.cells ~= nil and not options.ignore_cells))
            took = env.os.clock()
        end)
        fake_computer.add_api(computer, "rom/apis/gps.lua")
        fake_computer.add_modem(computer, "back")

        local now, phases = 0, {}
        for i in ipairs(options.cells or {}) do phases[i] = math.random() * 2 end
        local function cell_fixes()
            local list = {}
            for i, cell in ipairs(options.cells or {}) do
                local at = now - (now - phases[i]) % 2
                while at >= now - 10 do
                    local heard = math.ceil(at / TICK - 1e-9) * TICK
                    if heard <= now then
                        list[#list + 1] = {
                            x = cell[1], y = cell[2], z = cell[3], distance = apart(path(heard), cell),
                            age = now - heard, verified = true,
                        }
                    end
                    at = at - 2
                end
            end
            return list
        end
        computer.env.net = { cell = { fixes = cell_fixes } }

        local sends, queue = {}, {}
        for i in ipairs(hosts) do
            sends[i] = { next = math.random() * 2 - 2, cold = math.random() * (options.cold or 0) }
        end
        computer.step()
        for _ = 1, math.ceil(((options.timeout or 5) + 1) / TICK) do
            now = now + TICK
            for i, host in ipairs(hosts) do
                local send = sends[i]
                while send.next <= now do
                    if send.next >= 0 then
                        send.first = send.first or send.next + send.cold
                        queue[#queue + 1] = { host = host, arrive = math.max(send.next, send.first) }
                    end
                    send.next = send.next + 2
                end
            end
            computer.advance(TICK)
            for i = #queue, 1, -1 do
                local packet = queue[i]
                if packet.arrive <= now then
                    table.remove(queue, i)
                    local from = path(now - (options.jitter or 0) * math.random())
                    computer.queue_event("modem_message", "back", 65534, 65534, packet.host, apart(from, packet.host))
                end
            end
            while computer.step() do end
            if coroutine.status(computer.co) == "dead" then break end
        end
        return result, took, path(took or now)
    end

    local function standing(at) return function() return at end end

    -- Going steadily in a straight line, some way or other.
    local function steadily(speed)
        local angle = math.random() * 2 * math.pi
        local vx, vz = math.cos(angle) * speed, math.sin(angle) * speed
        return function(t) return { here[1] + vx * t, here[2], here[3] + vz * t } end
    end

    -- Going along with a sway to either side, as people do.
    local function weaving(speed)
        local angle, phase = math.random() * 2 * math.pi, math.random() * 2 * math.pi
        local vx, vz = math.cos(angle) * speed, math.sin(angle) * speed
        return function(t)
            local sway = math.sin(phase + 2 * math.pi * t / 3)
            return { here[1] + vx * t - math.sin(angle) * sway, here[2], here[3] + vz * t + math.cos(angle) * sway }
        end
    end

    --[[ Call gps.locate several times, and check each answer: it's never further off than it says (or than `times`
    that, if given), and no further than `within` (if given). Returns how many calls found nothing, and the longest
    one took. ]]
    local function check(hosts, make_path, options, within, times)
        local none, longest = 0, 0
        for round = 1, 8 do
            local result, took, truth = locate(hosts, make_path(), options)
            if result[1] == nil then
                none = none + 1
            else
                local miss = apart(result, truth)
                expect(miss <= (times or 1) * result[4] + 0.02)
                    :describe(("Round %d: off by %.2f, said %.2f"):format(round, miss, result[4])):eq(true)
                if within then
                    expect(miss <= within):describe(("Round %d: off by %.2f"):format(round, miss)):eq(true)
                end
                longest = math.max(longest, took)
            end
            yield()
        end
        return none, longest
    end

    it("finds a computer which stays put exactly, once a host is heard again", function()
        math.randomseed(1)
        for round = 1, 8 do
            local result, took = locate(satellite(tetra, low), standing(here), {})
            expect(result):same { n = 4, 100.5, 70, -40.5, 0 }
            -- Not before one host has had its second turn, and no later than the last has.
            expect(took >= 1.95 and took <= 4.1):describe(("Round %d took %.2f"):format(round, took)):eq(true)
            yield()
        end
    end)

    it("finds a computer which goes steadily, however far the satellite", function()
        math.randomseed(2)
        for _, centre in ipairs { slant, low } do
            local none, longest = check(satellite(tetra, centre), function() return steadily(4.3) end, {}, 0.1)
            expect(none):eq(0)
            expect(longest <= 4.1):describe(("Took %.2f"):format(longest)):eq(true)
        end
    end)

    it("finds a computer flying past", function()
        math.randomseed(3)
        expect((check(satellite(tetra, low), function() return steadily(30) end, {}, 1))):eq(0)
    end)

    it("finds a computer whose first packets waited for their links", function()
        math.randomseed(4)
        -- A host's second packet may come right behind its first then, which says nothing of how we're moving: its
        -- third does, up to six seconds in.
        local options = { cold = 2, timeout = 8 }
        local none, longest = check(satellite(tetra, slant), function() return steadily(4.3) end, options, 1)
        expect(none):eq(0)
        expect(longest <= 6.05):describe(("Took %.2f"):format(longest)):eq(true)
        -- When the time is up before that, it says how far off it may be.
        expect((check(satellite(tetra, slant), function() return steadily(4.3) end, { cold = 2 }))):eq(0)
    end)

    it("says how far off a computer which weaves may be", function()
        math.randomseed(5)
        -- It's hundreds of blocks out at times: what matters is that it says so.
        expect((check(satellite(tetra, low), function() return weaving(4.3) end, {}))):eq(0)
        expect((check(satellite(tetra, slant), function() return steadily(4.3) end, { jitter = TICK }))):eq(0)
    end)

    it("doesn't say a computer on the move is exactly somewhere it isn't, before the time is up", function()
        math.randomseed(6)
        -- All four hosts are heard within two seconds, from somewhere else each. Before a host was heard twice there
        -- was no telling that from standing still, and it answered then: 2000 blocks off, sure of itself.
        for round = 1, 8 do
            local result, took, truth = locate(satellite(tetra, low), steadily(30), {})
            expect(took > 2):describe(("Round %d took %.2f"):format(round, took)):eq(true)
            expect(apart(result, truth) <= result[4] + 0.02):eq(true)
            yield()
        end
    end)

    describe("with hosts all at one height", function()
        it("can't tell which side of them a computer which stays put is", function()
            math.randomseed(7)
            expect((locate(satellite(flat, slant), standing(here), {}))):same { n = 1 }
        end)

        it("can't tell which side of them a computer on the move is either", function()
            math.randomseed(8)
            -- It used to be put at the hosts' height, 530 blocks up, exactly.
            expect((check(satellite(flat, slant), function() return steadily(4.3) end, {}))):eq(8)
            expect((check(satellite(flat, low), function() return steadily(30) end, {}))):eq(8)
            expect((check(satellite(flat, slant), function() return weaving(4.3) end, { jitter = TICK }))):eq(8)
        end)

        it("is told the side by a cell", function()
            math.randomseed(9)
            for _ = 1, 8 do
                local result, took = locate(satellite(flat, slant), standing(here), { cells = { cells[1] } })
                expect(result):same { n = 4, 100.5, 70, -40.5, 0 }
                expect(took <= 2.1):describe(("Took %.2f"):format(took)):eq(true)
                yield()
            end
        end)

        it("only uses cells when asked to", function()
            math.randomseed(10)
            local options = { cells = { cells[1] }, ignore_cells = true }
            expect((locate(satellite(flat, slant), standing(here), options))):same { n = 1 }
        end)
    end)

    describe("with cells", function()
        it("finds a computer on the move far better", function()
            math.randomseed(11)
            local options = { jitter = TICK, cells = cells }
            expect((check(satellite(tetra, low), function() return steadily(4.3) end, options, 5))):eq(0)
            expect((check(satellite(flat, low), function() return steadily(4.3) end, options, 5))):eq(0)
        end)

        it("finds a computer which stays put as soon as anything is heard again", function()
            math.randomseed(12)
            for _ = 1, 8 do
                local result, took = locate(satellite(tetra, low), standing(here), { cells = cells })
                expect(result):same { n = 4, 100.5, 70, -40.5, 0 }
                expect(took <= 2.1):describe(("Took %.2f"):format(took)):eq(true)
                yield()
            end
        end)

        it("works without any hosts", function()
            math.randomseed(13)
            local four = { cells[1], cells[2], cells[3], { -300, 200, -200 } }
            for _ = 1, 4 do
                local result, took = locate({}, standing(here), { cells = four })
                expect(result):same { n = 4, 100.5, 70, -40.5, 0 }
                expect(took <= 2.1):describe(("Took %.2f"):format(took)):eq(true)
            end
            -- On the move, once it's plain that there are no hosts to wait for.
            local none, longest = check({}, function() return steadily(4.3) end, { cells = four }, 1)
            expect(none):eq(0)
            expect(longest <= 3):describe(("Took %.2f"):format(longest)):eq(true)
        end)
    end)
end)
