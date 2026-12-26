-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

describe("cc.internal.locate", function()
    local locate = require "cc.internal.locate".locate
    local yield = require "support.yield"

    local function distance(a, b)
        return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 + (a[3] - b[3]) ^ 2)
    end

    -- Fixes from places, heard from `at` (or from where `at(age)` says we were that long ago).
    local function fixes(places, at, ages)
        local result = {}
        for i, place in ipairs(places) do
            local age = ages and ages[i] or 0
            local from = type(at) == "function" and at(age) or at
            result[i] = { x = place[1], y = place[2], z = place[3], distance = distance(place, from), age = age }
        end
        return result
    end

    local hosts = { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 }, { 5, 5, 10 } }

    it("finds a computer which stays put exactly", function()
        expect({ locate(fixes(hosts, { 12, 23, 52 })) }):same { 12, 23, 52, 0 }
        expect({ locate(fixes(hosts, { -3000, 64, 1200 }), 5) }):same { -3000, 64, 1200, 0 }
    end)

    it("finds computers anywhere", function()
        math.randomseed(1)
        local spread = { { 0, 0, 0 }, { 0, 16, 16 }, { 16, 16, 0 }, { 16, 0, 16 } }
        for _ = 1, 200 do
            local at = { (math.random() - 0.5) * 20000, (math.random() - 0.5) * 1024, (math.random() - 0.5) * 20000 }
            local x, y, z, off = locate(fixes(spread, at))
            expect(math.abs(x - at[1]) <= 0.01 and math.abs(y - at[2]) <= 0.01 and math.abs(z - at[3]) <= 0.01)
                :describe(("At %.2f, %.2f, %.2f, found %s, %s, %s"):format(at[1], at[2], at[3], x, y, z)):eq(true)
            expect(off):eq(0)
        end
    end)

    it("takes the newest fix from each place", function()
        local list = fixes({ { 5, 5, 5 }, table.unpack(hosts) }, { 12, 23, 52 })
        list[1].distance, list[1].age = 1000, 5
        expect({ locate(list) }):same { 12, 23, 52, 0 }
    end)

    it("needs three places, not on a line", function()
        expect({ locate({}) }):same { nil, "too few" }
        expect({ locate(fixes({ { 0, 0, 0 }, { 10, 0, 0 } }, { 3, 4, 5 })) }):same { nil, "too few" }
        expect({ locate(fixes({ { 0, 0, 0 }, { 10, 0, 0 }, { 20, 0, 0 }, { 30, 0, 0 } }, { 3, 4, 5 })) })
            :same { nil, "too few" }
    end)

    it("can't tell which side of the places' plane we're on", function()
        -- Three places, or any number at one height.
        expect({ locate(fixes({ { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 } }, { 12, 23, 52 })) })
            :same { nil, "ambiguous", { 12, 23, 52 }, { 12, 23, -42 } }
        local level = { { 0, 100, 0 }, { 500, 100, 0 }, { 0, 100, 500 }, { 500, 100, 500 } }
        local x, why, one, other = locate(fixes(level, { 200, 64, 300 }))
        expect({ x, why }):same { nil, "ambiguous" }
        expect({ one[2], other[2] }):same { 136, 64 }

        -- Unless we're in it.
        expect({ locate(fixes(level, { 200, 100, 300 })) }):same { 200, 100, 300, 0 }
    end)

    it("is right at a place", function()
        expect({ locate(fixes(hosts, { 5, 10, 5 })) }):same { 5, 10, 5, 0 }
    end)

    -- A satellite of four hosts a few blocks apart, and another host far away: due south, and further off to one side.
    local satellite = { { 109535, 2031, -681056 }, { 109528, 2031, -681056 }, { 109535, 2031, -681049 }, { 109529, 2025, -681050 } }
    local far_hosts = { { 109527, 2030, -691049 }, { 137531, 2028, -651050 } }

    it("finds a computer among hosts close together and one far away", function()
        -- Whichever was heard last: it used to take them for places on a line when that was the far one, as seen
        -- from there the others are all the same way.
        for _, far in ipairs(far_hosts) do
            local places = { far, table.unpack(satellite) }
            for _, at in ipairs { { 108200.3, 150, -681300.7 }, { 112500, 64, -679000 }, { 109000, 300, -686000 } } do
                for newest = 1, #places do
                    local ages = {}
                    for i = 1, #places do ages[i] = i == newest and 0 or 0.3 * i end
                    expect({ locate(fixes(places, at, ages)) })
                        :describe(("At %s, %s, %s with the far host at %s, %s, %s, hearing place %d last"):format(
                            at[1], at[2], at[3], far[1], far[2], far[3], newest
                        )):same { at[1], at[2], at[3], 0 }
                end
            end
        end
    end)

    describe("on the move", function()
        -- Going along at 5 blocks a second, hearing each place half a second after the last.
        local function moving(age) return { 1000 - 5 * age, 70, 400 } end
        local ages = { 0, 0.5, 1, 1.5, 2, 2.5 }

        local function check(places)
            local x, y, z, off = locate(fixes(places, moving, ages), 5)
            local miss = distance({ x, y, z }, moving(0))
            expect(off > 0):describe("The error, " .. tostring(off)):eq(true)
            expect(miss <= off):describe(("Off by %.2f, said %.2f"):format(miss, off)):eq(true)
            return off, miss
        end

        it("says how far off it may be", function()
            local off = check { { 0, 300, 0 }, { 2000, 0, 0 }, { 0, 0, 1000 }, { 2000, 300, 1000 }, { 1000, 250, -500 }, { 1000, 10, 1500 } }
            expect(off < 40):describe("The error, " .. off):eq(true)
        end)

        it("may be either side of places at much the same height, seen from far away", function()
            check { { 0, 120, 0 }, { 2000, 90, 0 }, { 0, 150, 1000 }, { 2000, 60, 1000 }, { 1000, 200, -500 }, { 1000, 20, 1500 } }
        end)

        it("is exact again for fixes heard at once", function()
            local list = fixes(hosts, { 300, 80, 20 })
            expect({ locate(list, 5) }):same { 300, 80, 20, 0 }
        end)
    end)

    describe("working out how it's moving", function()
        -- Fixes of places in turn, one every 0.4 seconds, the newest just now, heard from where `at(age)` says we were.
        local function heard(places, count, at)
            local list = {}
            for k = 1, count do
                local place, age = places[(k - 1) % #places + 1], (count - k) * 0.4
                local from = at(age)
                list[k] = { x = place[1], y = place[2], z = place[3], distance = distance(place, from), age = age }
            end
            return list
        end
        local spread = { { 0, 300, 0 }, { 2000, 0, 0 }, { 0, 0, 1000 }, { 2000, 300, 1000 }, { 1000, 250, -500 }, { 1000, 10, 1500 } }

        -- Where it is, and the error: no more than a turn since the third newest place's fix (0.8 seconds) could
        -- account for, at its speed, and `doubt` more, as it doesn't know to better than a tick when each fix was
        -- heard.
        local function exactly(list, where, speed, doubt)
            local x, y, z, off = locate(list)
            expect({ x, y, z }):same(where)
            local turn = 2 * speed * 0.8
            expect(off > turn and off <= turn + doubt):describe("The error, " .. tostring(off)):eq(true)
        end

        it("finds a computer going steadily in a straight line exactly", function()
            local function at(age) return { 1000 - 5 * age, 70 + 0.5 * age, 400 + 3 * age } end
            exactly(heard(spread, 12, at), { 1000, 70, 400 }, math.sqrt(5 ^ 2 + 0.5 ^ 2 + 3 ^ 2), 2)
        end)

        it("finds a computer walking past a small constellation", function()
            -- A 10-block cube 300 blocks away, each host heard twice.
            local cube = { { 0, 70, 0 }, { 10, 70, 0 }, { 0, 70, 10 }, { 0, 80, 0 } }
            local function at(age) return { 300 - 4 * age, 64, 100 } end
            -- From there the hosts are all in much the same direction, so a tick's doubt counts for more.
            exactly(heard(cube, 8, at), { 300, 64, 100 }, 4, 10)
        end)

        it("finds a computer going steadily under one satellite, which standing still puts far off", function()
            -- Four hosts 8 blocks apart, 3000 blocks away, each heard twice, two seconds apart, half a second after
            -- the last: the distances, each from somewhere else, put a computer which stood still hundreds of blocks
            -- off, and the fit used to start from there and not find its way back.
            local satellite = { { 2500, 600, 1500 }, { 2508, 600, 1500 }, { 2500, 600, 1508 }, { 2504, 606, 1504 } }
            for _, velocity in ipairs { { 4.3, 0, 0 }, { -3, 0, 3 }, { 0, 0, -30 }, { 20, 5, 20 } } do
                local function at(age) return { 100 - velocity[1] * age, 70 - velocity[2] * age, -40 - velocity[3] * age } end
                local list = {}
                for k = 1, 8 do
                    local place, age = satellite[(k - 1) % 4 + 1], (8 - k) * 0.5
                    list[k] = { x = place[1], y = place[2], z = place[3], distance = distance(place, at(age)), age = age }
                end
                local x, y, z, off = locate(list)
                local miss = distance({ x, y, z }, at(0))
                expect(miss <= 0.05):describe(("Going %s, %s, %s: off by %.2f"):format(
                    velocity[1], velocity[2], velocity[3], miss
                )):eq(true)
                expect(off > 0 and off < math.huge):describe("The error, " .. tostring(off)):eq(true)
            end
        end)

        it("finds a computer on the move among hosts close together and one far away", function()
            -- Each host heard three times, two seconds apart, 0.4 seconds after the last, whichever was heard last.
            for _, far in ipairs(far_hosts) do
                local places = { far, table.unpack(satellite) }
                local function at(age) return { 108200.3 - 9 * age, 150, -681300.7 - 9.4 * age } end
                for newest = 1, #places do
                    local list = {}
                    for i, place in ipairs(places) do
                        local phase = ((i - newest) % #places) * 0.4
                        for _, age in ipairs { phase, phase + 2, phase + 4 } do
                            list[#list + 1] = { x = place[1], y = place[2], z = place[3], distance = distance(place, at(age)), age = age }
                        end
                    end
                    local x, y, z, off = locate(list)
                    local what = ("With the far host at %s, %s, %s, hearing place %d last"):format(far[1], far[2], far[3], newest)
                    expect(x):describe(what .. ": " .. tostring(y)):ne(nil)
                    local miss = distance({ x, y, z }, at(0))
                    expect(miss <= math.max(off, 0.05)):describe(("%s: off by %.2f, said %s"):format(what, miss, off)):eq(true)
                    expect(off < math.huge):describe(what .. ": the error"):eq(true)
                    yield()
                end
            end
        end)

        it("can't tell which side of places in a plane a computer on the move is", function()
            -- Four hosts at one height, each heard twice by a computer going along 530 blocks below: either side of
            -- them fits as well. (It used to be put in their plane.)
            local level = { { 2500, 600, 1500 }, { 2510, 600, 1500 }, { 2500, 600, 1510 }, { 2510, 600, 1510 } }
            local function heard_at(speed, places)
                local function at(age) return { 100 - speed * age, 70, -40 + speed / 2 * age } end
                local list = {}
                for k = 1, 2 * places do
                    local place, age = level[(k - 1) % places + 1], (2 * places - k) * 0.5
                    list[k] = { x = place[1], y = place[2], z = place[3], distance = distance(place, at(age)), age = age }
                end
                return list
            end

            local x, why, one, other = locate(heard_at(30, 4))
            expect({ x, why }):same { nil, "ambiguous" }
            expect(distance(other, { 100, 70, -40 }) <= 0.05):describe(textutils.serialise(other)):eq(true)
            expect(distance(one, { 100, 1130, -40 }) <= 0.05):describe(textutils.serialise(one)):eq(true)

            -- At walking pace the distances say less of where either place is, but as much of there being two.
            x, why, one, other = locate(heard_at(4, 4))
            expect({ x, why }):same { nil, "ambiguous" }
            expect({ one[1], one[3] }):same { other[1], other[3] }
            expect(math.abs(one[2] + other[2] - 1200) <= 0.05):describe(textutils.serialise { one, other }):eq(true)

            -- Three hosts, each heard twice: too few fixes to work out how it's moving, but enough to know that.
            expect({ (select(2, locate(heard_at(4, 3)))) }):same { "ambiguous" }
        end)

        it("says how far off a computer which turned may be", function()
            -- North for a while, then east for the last two seconds.
            local function at(age)
                if age <= 2 then return { 1000 - 4 * age, 70, 400 } end
                return { 992, 70, 400 + 4 * (age - 2) }
            end
            local x, y, z, off = locate(heard(spread, 12, at))
            local miss = distance({ x, y, z }, at(0))
            expect(off > 0):describe("The error, " .. tostring(off)):eq(true)
            expect(miss <= off):describe(("Off by %.2f, said %.2f"):format(miss, off)):eq(true)
        end)

        it("doesn't say it's closer than it is, wherever it turns", function()
            local layouts = {
                spread,
                { { 900, 70, 300 }, { 910, 70, 300 }, { 900, 70, 310 }, { 900, 80, 300 } },
                { { 700, 90, 200 }, { 1300, 140, 300 }, { 900, 60, 800 }, { 1200, 110, 700 } },
            }
            for _, places in ipairs(layouts) do
                for _, turn in ipairs { 0.5, 1, 2, 4 } do
                    for _, way in ipairs { { 0, 1 }, { 0.7, 0.7 }, { -1, 0 } } do
                        -- Going one way for the last `turn` seconds, and another before.
                        local function at(age)
                            if age <= turn then return { 1000 - 4 * age, 70, 400 } end
                            local back = age - turn
                            return { 1000 - 4 * turn - 4 * way[1] * back, 70, 400 - 4 * way[2] * back }
                        end
                        local x, y, z, off = locate(heard(places, 12, at))
                        local miss = distance({ x, y, z }, at(0))
                        expect(miss <= off):describe(("Turning %s, %s after %s seconds: off by %.2f, said %.2f"):format(
                            way[1], way[2], turn, miss, off
                        )):eq(true)
                        yield()
                    end
                end
            end
        end)
    end)

    it("says it's further off where the places are at much the same height", function()
        -- Distances a little off, from places at different heights, and at much the same height.
        local function off(places)
            local list = fixes(places, { 1000, 70, 400 })
            for i, fix in ipairs(list) do fix.distance = fix.distance + (i % 2 == 0 and 2 or -2) end
            local _, _, _, result = locate(list)
            return result
        end
        local spread = off { { 0, 300, 0 }, { 2000, 0, 0 }, { 0, 0, 1000 }, { 2000, 300, 1000 }, { 1000, 250, -500 }, { 1000, 10, 1500 } }
        local level = off { { 0, 100, 0 }, { 2000, 101, 0 }, { 0, 100, 1000 }, { 2000, 102, 1000 }, { 1000, 101, -500 }, { 1000, 100, 1500 } }
        expect(spread > 0 and level > spread * 2):describe(("Level %.2f, spread %.2f"):format(level, spread)):eq(true)
    end)
end)
