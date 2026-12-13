-- SPDX-FileCopyrightText: 2019 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

describe("The gps library", function()
    describe("gps.locate", function()
        it("validates arguments", function()
            stub(_G, "commands", { getBlockPosition = function()
            end, })

            gps.locate()
            gps.locate(1)
            gps.locate(1, true)
            gps.locate(1, true, true)

            expect.error(gps.locate, ""):eq("bad argument #1 (number expected, got string)")
            expect.error(gps.locate, 1, ""):eq("bad argument #2 (boolean expected, got string)")
            expect.error(gps.locate, 1, true, ""):eq("bad argument #3 (boolean expected, got string)")
        end)
    end)

    describe("on fake computers", function()
        local fake_computer = require "support.fake_computer"

        local function gps_receiver(x, y, z, fn)
            local computer = fake_computer.make_computer(1, fn)
            computer.position = vector.new(x, y, z)
            fake_computer.add_api(computer, "rom/apis/gps.lua")
            fake_computer.add_api(computer, "rom/apis/vector.lua")

            local modem = fake_computer.add_modem(computer, "back")
            return computer, modem
        end

        local function gps_hosts(computer, modem, positions)
            local computers = {}
            for _, position in pairs(positions) do
                local position = vector.new(position[1], position[2], position[3])
                local host = fake_computer.make_computer(99, function(env)
                    env.loadfile("/rom/programs/gps.lua")("host", position.x, position.y, position.z)
                end)
                host.position = position
                fake_computer.add_api(host, "rom/apis/gps.lua")
                fake_computer.add_api(host, "rom/apis/vector.lua")

                local host_modem = fake_computer.add_modem(host, "back")
                fake_computer.add_modem_edge(modem, host_modem)

                computers[#computers + 1] = host
            end

            computers[#computers + 1] = computer -- Run the computer after hosts have started
            return computers
        end

        -- Let the hosts send for a while, the computer listening.
        local function listen(computers, seconds)
            fake_computer.run_all(computers, false)
            for _ = 1, seconds * 4 do
                fake_computer.advance_all(computers, 0.25)
                fake_computer.run_all(computers, false)
            end
        end

        it("locates a computer", function()
            local computer, modem = gps_receiver(12, 23, 52, function(env)
                expect({ env.gps.locate() }):same { 12, 23, 52, 0 }
            end)
            local computers = gps_hosts(computer, modem, {
                { 5, 5, 5 },
                { 10, 5, 5 },
                { 5, 10, 5 },
                { 5, 5, 10 },
            })

            -- Once a host has been heard again, as far away as before: it stays put.
            listen(computers, 4)
            fake_computer.run_all(computers, { computer })
        end)

        it("doesn't answer before a host is heard again, which says it stays put", function()
            local starts = { 0.1, 0.35, 0.6, 0.85 }
            stub(math, "random", function() return table.remove(starts, 1) end)
            local result, took
            local computer, modem = gps_receiver(12, 23, 52, function(env)
                result = { env.gps.locate() }
                took = env.os.clock()
            end)
            local computers = gps_hosts(computer, modem, { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 }, { 5, 5, 10 } })

            -- All four are heard by 1.7 seconds: the first again at 2.2.
            listen(computers, 2)
            expect(result):eq(nil)
            listen(computers, 1)
            expect(result):same { 12, 23, 52, 0 }
            expect(took):eq(2.25)
        end)

        it("answers when the time is up, taking it that it stayed put", function()
            local starts = { 0.1, 0.35, 0.6, 0.85 }
            stub(math, "random", function() return table.remove(starts, 1) end)
            local result
            local computer, modem = gps_receiver(12, 23, 52, function(env) result = { env.gps.locate(2) } end)
            local computers = gps_hosts(computer, modem, { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 }, { 5, 5, 10 } })
            listen(computers, 2)
            expect(result):same { 12, 23, 52, 0 }
        end)

        it("doesn't wait for a host which was heard once and has gone quiet", function()
            local starts = { 0.1, 0.35, 0.6, 0.85, 0.5 }
            stub(math, "random", function() return table.remove(starts, 1) end)
            local result, took
            local computer, modem
            computer, modem = gps_receiver(12, 23, 52, function(env)
                result = { env.gps.locate(10) }
                took = env.os.clock()
            end)
            local computers = gps_hosts(computer, modem, { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 }, { 5, 5, 10 }, { 9, 9, 9 } })
            local fifth = computers[5]

            -- The computer walks, so it must hear each host twice. The fifth host is heard once, at 1 second, and
            -- then stops: by 3.7 seconds the others have been heard twice, but it isn't given up on yet.
            fake_computer.run_all(computers, false)
            for step = 1, 32 do
                computer.position = vector.new(12 + step, 23, 52)
                if step == 6 then fifth.step = function() return false end end
                fake_computer.advance_all(computers, 0.25)
                fake_computer.run_all(computers, false)
            end
            expect(result and #result):eq(4)
            expect(took > 4 and took < 6):describe("Took " .. tostring(took)):eq(true)
        end)

        pending("locates computers at random positions", function()
            -- Sample a float value in [-range, range]
            local function sample(range) return (math.random() - 0.5) * (range * 2) end

            local accuracy = 0.01

            -- The range in the X and Z axis
            local xz_range = 10000

            -- We set up a computer which waits for a reset signal, then updates the
            -- position local. This is a little ugly, but significantly faster doing
            -- it outside the loop.
            local position
            local computer, modem = gps_receiver(0, 0, 0, function(env)
                while true do
                    os.pullEvent("reset")
                    position = table.pack(env.gps.locate())
                end
            end)

            local d = 16
            local computers = gps_hosts(computer, modem, {
                { 0, 0, 0 },
                { 0, d, d },
                { d, d, 0 },
                { d, 0, d },
            })

            -- Now place our computer at random positions, and check it is found correctly.
            for i = 1, 10000 do
                position = nil
                local x, y, z = sample(xz_range), sample(512), sample(xz_range)
                computer.position = vector.new(x, y, z)
                computer.queue_event("reset")

                fake_computer.run_all(computers, false)
                fake_computer.advance_all(computers, 2)
                fake_computer.run_all(computers, false)


                if
                    position.n ~= 4 or
                    math.abs(position[1] - x) > accuracy or
                    math.abs(position[2] - y) > accuracy or
                    math.abs(position[3] - z) > accuracy
                then
                    expect(position):same { x, y, z }
                end

                if i % 1000 == 0 then os.queueEvent("yield") os.pullEvent("yield") end
            end
        end)

        it("works out how it's moving while it walks, and so where it is", function()
            -- Hosts send at 0.2, 0.7, 1.2 and 1.7 seconds, and every two seconds after, while the computer walks along
            -- at 4 blocks a second.
            local starts = { 0.1, 0.35, 0.6, 0.85 }
            stub(math, "random", function() return table.remove(starts, 1) end)
            local result, where
            local computer, modem
            computer, modem = gps_receiver(12, 23, 52, function(env)
                result = { env.gps.locate() }
                where = computer.position
            end)
            local computers = gps_hosts(computer, modem, {
                { 5, 5, 5 },
                { 10, 5, 5 },
                { 5, 10, 5 },
                { 5, 5, 10 },
            })

            fake_computer.run_all(computers, false)
            for step = 1, 20 do
                computer.position = vector.new(12 + step, 23, 52)
                fake_computer.advance_all(computers, 0.25)
                fake_computer.run_all(computers, false)
            end
            -- Once it has heard each host twice, it knows. It might have turned since, which it can't hear yet.
            expect(result and #result):eq(4)
            expect({ result[1], result[2], result[3] }):same { where.x, where.y, where.z }
            -- That's 8 blocks. And it doesn't know to better than a tick when it heard each host, which counts for as
            -- much again, 50 blocks from hosts 5 apart.
            expect(result[4] > 8 and result[4] <= 16):describe("The error, " .. tostring(result[4])):eq(true)
        end)

        it("fails to locate a computer with insufficient hosts", function()
            local computer, modem = gps_receiver(12, 23, 52, function(env)
                local x, y, z = env.gps.locate()
                expect({ x, y, z }):same { nil, nil, nil }
            end)
            local computers = gps_hosts(computer, modem, {
                { 5, 5, 5 },
                { 10, 5, 5 },
                { 5, 10, 5 },
            })

            -- It hears all three, and gives up once its time is up.
            fake_computer.run_all(computers, false)
            fake_computer.advance_all(computers, 2)
            fake_computer.run_all(computers, false)
            fake_computer.advance_all(computers, 3)
            fake_computer.run_all(computers, { computer })
        end)

        -- A computer at 8, 8, 8 which sends what it likes on the GPS channel, half a second in.
        local function liar(computers, modem, send)
            local host = fake_computer.make_computer(98, function(env)
                env.os.sleep(0.5)
                send(function(message) env.peripheral.call("back", "transmit", gps.CHANNEL_GPS, gps.CHANNEL_GPS, message) end)
            end)
            host.position = vector.new(8, 8, 8)
            fake_computer.add_modem_edge(modem, fake_computer.add_modem(host, "back"))
            table.insert(computers, 1, host)
        end

        local function finite(x) return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge end

        it("isn't broken by hosts which say odd things", function()
            local result
            local computer, modem = gps_receiver(12, 23, 52, function(env) result = table.pack(pcall(env.gps.locate)) end)
            local computers = gps_hosts(computer, modem, { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 }, { 5, 5, 10 } })
            liar(computers, modem, function(transmit)
                for _, message in ipairs {
                    { 0 / 0, 1, 1 }, { "1e400", 2, 3 }, { 1e308, 0, 0 }, { "x", "y", "z" }, { 1, 2 }, { 1, 2, 3, 4 },
                    { {}, 1, 1 }, "hello", 5, { math.huge, -math.huge, 0 }, { "0x10", " 5 ", "1e2" }, { -1e308, 1e308, 0 },
                } do
                    transmit(message)
                end
            end)

            fake_computer.run_all(computers, false)
            for _ = 1, 25 do
                fake_computer.advance_all(computers, 0.25)
                fake_computer.run_all(computers, false)
            end
            expect(result and result[1]):describe(tostring(result and result[2])):eq(true)
            if result[2] ~= nil then
                expect(finite(result[2]) and finite(result[3]) and finite(result[4])):eq(true)
                expect(result[5] == math.huge or (finite(result[5]) and result[5] >= 0)):eq(true)
            end
        end)

        it("keeps up with a flood of made-up hosts", function()
            local result
            local computer, modem = gps_receiver(12, 23, 52, function(env) result = table.pack(pcall(env.gps.locate)) end)
            local computers = gps_hosts(computer, modem, { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 10, 5 }, { 5, 5, 10 } })
            liar(computers, modem, function(transmit)
                for i = 1, 2000 do transmit({ i, 64 + i % 50, -i }) end
            end)

            local start = os.epoch("utc")
            fake_computer.run_all(computers, false)
            for _ = 1, 25 do
                fake_computer.advance_all(computers, 0.25)
                fake_computer.run_all(computers, false)
            end
            local took = os.epoch("utc") - start
            expect(result and result[1]):describe(tostring(result and result[2])):eq(true)
            -- Before only the first few hosts counted, this took long enough to fail.
            expect(took < 6000):describe(("Took %d ms"):format(took)):eq(true)
        end)

        it("doesn't fail on duplicate hosts", function()
            local computer, modem = gps_receiver(12, 23, 52, function(env)
                local x, y, z = env.gps.locate()
                expect({ x, y, z }):same { 12, 23, 52 }
            end)
            local computers = gps_hosts(computer, modem, {
                { 5, 5, 5 },
                { 5, 5, 5 },
                { 10, 5, 5 },
                { 5, 10, 5 },
                { 5, 5, 10 },
            })

            listen(computers, 4)
            fake_computer.run_all(computers, { computer })
        end)

        describe("with cells", function()
            -- Three hosts at one height, which can't say whether the computer is above or below them.
            local level = { { 5, 5, 5 }, { 10, 5, 5 }, { 5, 5, 10 } }
            local here = vector.new(12, 23, 52)

            -- What a phone would say of a cell: where it says it is, and how far away it was, twice.
            local function cell(x, y, z, verified, distance)
                distance = distance or (vector.new(x, y, z) - here):length()
                return
                    { id = 7, x = x, y = y, z = z, distance = distance, age = 0.4, verified = verified },
                    { id = 7, x = x, y = y, z = z, distance = distance, age = 2.4, verified = verified }
            end

            local function locate_with(fixes, use)
                local result
                local computer, modem = gps_receiver(here.x, here.y, here.z, function(env)
                    result = table.pack(env.gps.locate(5, false, use))
                end)
                computer.env.net = { cell = { fixes = fixes } }
                listen(gps_hosts(computer, modem, level), 6)
                return result
            end

            it("uses them when asked to", function()
                local fixes = function() return { cell(40, 30, 20, true) } end
                expect(locate_with(fixes, true)):same { n = 4, 12, 23, 52, 0 }
                expect(locate_with(fixes, false)):same { n = 1 }
                expect(locate_with(fixes, nil)):same { n = 1 }
            end)

            it("only takes the word of cells anyone could fake when the others aren't enough", function()
                expect(locate_with(function() return { cell(40, 30, 20, false) } end, true)):same { n = 4, 12, 23, 52, 0 }
                -- One which checked out says where we are: the other's word, which doesn't fit, isn't taken.
                local a1, a2 = cell(40, 30, 20, true)
                local b1, b2 = cell(-30, 60, 10, false, 500)
                expect(locate_with(function() return { a1, a2, b1, b2 } end, true)):same { n = 4, 12, 23, 52, 0 }
            end)

            it("takes a cell measured often to stay put by a fix from a while before", function()
                -- A phone measures the cell it's using every 0.4 seconds or so: the fix before the newest is too
                -- close to it to say much.
                local function fixes()
                    local list = {}
                    for i = 0, 6 do
                        list[#list + 1] = {
                            id = 7, x = 40, y = 30, z = 20, distance = (vector.new(40, 30, 20) - here):length(),
                            age = 0.1 + 0.4 * i, verified = true,
                        }
                    end
                    for _, at in ipairs { { -60, 90, 10 }, { 10, 70, -80 }, { 80, 40, 90 } } do
                        list[#list + 1] = {
                            id = 8, x = at[1], y = at[2], z = at[3], distance = (vector.new(at[1], at[2], at[3]) - here):length(),
                            age = 5, verified = true,
                        }
                    end
                    return list
                end
                -- No hosts at all: the cells say where it is, and that one says it hasn't moved.
                local result, took
                local computer = fake_computer.make_computer(1, function(env)
                    result = table.pack(env.gps.locate(5, false, true))
                    took = env.os.clock()
                end)
                fake_computer.add_api(computer, "rom/apis/gps.lua")
                fake_computer.add_modem(computer, "back")
                computer.env.net = { cell = { fixes = fixes } }
                listen({ computer }, 1)
                expect(result):same { n = 4, 12, 23, 52, 0 }
                expect(took):eq(0.5)
            end)

            it("does without them on a computer which doesn't listen for cells", function()
                expect(locate_with(function() return nil, "Not listening for cells" end, true)):same { n = 1 }
                expect(locate_with(function() error("No crypto") end, true)):same { n = 1 }
                expect(locate_with(function() return { 5, "cell", { x = "here" }, {} } end, true)):same { n = 1 }
                expect(locate_with(nil, true)):same { n = 1 }
            end)
        end)
    end)
end)
