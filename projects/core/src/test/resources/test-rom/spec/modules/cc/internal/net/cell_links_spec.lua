-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

describe("Cellular phones on the move", function()
    local helpers = require "support.net_helpers"
    local common = require "cc.internal.net.cell.common"
    local operator = require "support.cell_network".operator

    local ip = helpers.ip
    local SERVER = ip("10.0.0.60")

    --[[ A phone going along a line of cells (at `cells`), from 20, which has gone far enough to know it's on the move.
    `world` has the network (`setup`, `net`), the phone and its stack, and what both ends got of the numbered packets sent
    each way while it goes (`world.go`). `options` may have the operator's `options`, the `speed` (blocks a second), and
    whether the phone may use two cells (`two_links`). ]]
    local function moving(cells, options)
        options = options or {}
        local setup = operator(cells, options.operator)
        local net = setup.net
        net.latency.air, net.latency.backhaul = 0.05, 0.05
        local phone, stack = setup.add_phone(1, 20)
        if options.two_links == false then phone:set_two_links(false) end
        net.advance(5)
        expect(phone.state):eq("attached")

        local world = {
            setup = setup, net = net, phone = phone, stack = stack, hidden = {}, speed = options.speed or 10,
            up = {}, down = {}, sent = 0, sent_at = {},
        }
        -- Cells can be hidden from the phone, both ways, as behind a hill.
        local reach = net.reach
        net.reach = function(link, sender, receiver, ...)
            if sender and (sender.id == 1 and world.hidden[receiver.id] or receiver.id == 1 and world.hidden[sender.id]) then
                return false
            end
            return reach(link, sender, receiver, ...)
        end

        local function counter(got)
            return function(n) got[n] = got[n] or { at = net.time, count = 0 } got[n].count = got[n].count + 1 end
        end
        local phone_socket = assert(stack:udp_open(5000, counter(world.down)))
        local server_socket = assert(setup.server:udp_open(5001, counter(world.up)))

        --- Go on for some seconds, with ten packets a second each way.
        function world.go(seconds)
            for _ = 1, math.floor(seconds * 10 + 0.5) do
                setup.positions[1] = setup.positions[1] + world.speed * 0.1
                world.sent = world.sent + 1
                world.sent_at[world.sent] = net.time
                stack:udp_send(phone_socket, SERVER, 5001, world.sent)
                setup.server:udp_send(server_socket, phone.address, 5000, world.sent)
                net.advance(0.1)
            end
        end
        -- The longest any packet took from a given one on, and how many were lost or came twice. (Having stopped for a
        -- second, for the last ones to arrive.)
        function world.delivery(from)
            net.advance(1)
            local longest, lost, twice = 0, 0, 0
            for n = from or 1, world.sent do
                for _, got in ipairs { world.up[n] or false, world.down[n] or false } do
                    if not got then
                        lost = lost + 1
                    else
                        longest = math.max(longest, got.at - world.sent_at[n])
                        if got.count > 1 then twice = twice + 1 end
                    end
                end
            end
            return longest, lost, twice
        end
        function world.session()
            for _, session in pairs(setup.core.by_teid) do
                if session.phone == 1 then return session end
            end
        end
        -- The cells which have the phone, lowest first.
        function world.at()
            local ids = {}
            for _, entry in ipairs(setup.towers) do
                if entry.tower.phones[1] then ids[#ids + 1] = entry.id end
            end
            return ids
        end

        world.go(4)
        expect(phone:moving()):eq(true)
        return world
    end

    local function kinds_since(phone, count)
        local kinds = {}
        for i = count + 1, #phone.events do kinds[phone.events[i].kind] = (kinds[phone.events[i].kind] or 0) + 1 end
        return kinds
    end

    -- The IDs of a phone's two cells, lowest first.
    local function both(phone)
        local ids = { phone.cell, phone:info().second }
        table.sort(ids)
        return ids
    end

    describe("which use two cells", function()
        it("send everything through both, so losing one costs nothing", function()
            local world = moving({ 0, 80, 300 }, { speed = 5 })
            local phone = world.phone
            expect(both(phone)):same { 11, 12 }
            expect(world.at()):same { 11, 12 }
            local session = world.session()
            expect(session.cell):eq(phone.cell)
            expect(session.links[phone:info().second] ~= nil):eq(true)

            -- Its own goes, in the middle of everything.
            local events, from, lost_cell = #phone.events, world.sent + 1, phone.cell
            world.hidden[lost_cell] = true
            world.go(3)
            local longest, lost, twice = world.delivery(from)
            expect(lost):eq(0)
            expect(twice):eq(0)
            -- As long as it always takes: nothing waited.
            expect(longest < 0.25):describe("Took " .. longest):eq(true)
            -- The other is its own now, and it never lost service.
            expect(phone.cell ~= lost_cell):eq(true)
            expect(phone:info().fading):eq(nil)
            expect(kinds_since(phone, events)):same { handover = 1 }
            expect(world.session().cell):eq(phone.cell)
        end)

        it("replace a cell which is gone, and keep their own meanwhile", function()
            local world = moving({ 0, 60, 100 }, { speed = 5 })
            local phone = world.phone
            local second = phone:info().second
            expect(second ~= nil):eq(true)
            world.hidden[second] = true
            world.go(3)
            local other = phone:info().second
            expect(other ~= nil and other ~= second):eq(true)
            expect(phone.cell ~= second):eq(true)
            -- The core knows, and the cell which is gone has forgotten it.
            expect(world.at()):same(both(phone))
            local session = world.session()
            expect({ session.cell, (next(session.links)) }):same { phone.cell, other }
            expect(next(session.links, other)):eq(nil)
        end)

        it("go along many cells without a packet lost, late or twice", function()
            local world = moving({ 0, 60, 120, 180, 240, 300, 360 }, { speed = 20 })
            local from = world.sent + 1
            world.go(15)
            expect(world.phone.cell >= 16):eq(true)
            local longest, lost, twice = world.delivery(from)
            expect({ lost, twice }):same { 0, 0 }
            expect(longest < 0.25):describe("Took " .. longest):eq(true)
            expect(world.net.errors):same {}
        end)

        it("use one again once they stand still", function()
            local world = moving { 0, 60 }
            expect(world.phone:info().second ~= nil):eq(true)
            world.speed = 0
            world.go(15)
            expect(world.phone:moving()):eq(false)
            expect(world.phone:info().second):eq(nil)
            expect(world.at()):same { world.phone.cell }
            expect(world.session().links):eq(nil)
            local _, lost, twice = world.delivery()
            expect({ lost, twice }):same { 0, 0 }
        end)

        it("use one at once when they're told to, and two again", function()
            -- (Slowly enough not to be handed over meanwhile, which may lose a packet on its way.)
            local world = moving({ 0, 80, 160 }, { speed = 2 })
            local phone = world.phone
            expect(phone:info().two_links):eq(true)
            expect(phone:info().second ~= nil):eq(true)
            phone:set_two_links(false)
            expect(phone:info().second):eq(nil)
            world.net.advance(0.5)
            expect(world.at()):same { phone.cell }
            expect(world.session().links):eq(nil)
            world.go(4)
            expect(phone:info().second):eq(nil)
            expect(phone:info().two_links):eq(false)

            phone:set_two_links(true)
            world.go(2)
            expect(phone:info().second ~= nil):eq(true)
            local _, lost, twice = world.delivery()
            expect({ lost, twice }):same { 0, 0 }
        end)

        it("have another place's cell as their second, rather than a stronger one of the same", function()
            -- Two cells at 0 (on two carriers), and one further away.
            local world = moving({ 0, 90 }, {
                speed = 3, operator = { carriers = { "b20/1", "b20/2" }, bands = { { "b20", "b20" }, "b20" } },
            })
            local phone = world.phone
            local sites = { (common.site_of(phone.cell)), (common.site_of(phone:info().second)) }
            table.sort(sites)
            expect(sites):same { 11, 12 }
        end)

        it("get each message once, and send each once", function()
            local got, sent = {}, {}
            local world = moving({ 0, 60, 120 }, { speed = 10 })
            local phone, setup = world.phone, world.setup
            phone.on_message = function(from, text) got[#got + 1] = { from, text } end
            phone.on_sent = function(id, ok) sent[#sent + 1] = { id, ok } end
            local other_got = {}
            local other = setup.add_phone(2, 10)
            other.on_message = function(from, text) other_got[#other_got + 1] = { from, text } end
            world.go(3)
            expect(other.state):eq("attached")
            expect(phone:info().second ~= nil):eq(true)

            local _, id = phone:send_message("2", "Passing by")
            other:send_message("1", "Hello there")
            world.go(2)
            expect(got):same { { "2", "Hello there" } }
            expect(other_got):same { { "1", "Passing by" } }
            expect(sent):same { { id, true } }
        end)

        it("aren't confused by someone who says a cell doesn't know them", function()
            local world = moving({ 0, 60, 120 }, { speed = 5 })
            local phone, from = world.phone, world.sent + 1
            for _ = 1, 10 do
                phone:radio(phone.cell, { op = "unknown" }, -60)
                phone:radio(phone:info().second or phone.cell, { op = "unknown" }, -60)
                world.go(0.3)
            end
            world.go(2)
            expect(phone.state):eq("attached")
            expect(phone:info().second ~= nil):eq(true)
            local _, lost, twice = world.delivery(from)
            expect({ lost, twice }):same { 0, 0 }
        end)

        it("carry on when a cell of theirs restarts, or the core does", function()
            local world = moving({ 0, 60, 120, 180 }, { speed = 5 })
            local phone, events = world.phone, #world.phone.events
            world.setup.restart_cell(phone.cell - 10)
            world.go(4)
            expect(kinds_since(phone, events).lost):eq(nil)
            expect(phone.state):eq("attached")
            expect(both(phone)[2] ~= nil):eq(true)
            expect(world.at()):same(both(phone))

            -- The core forgets everyone, so it attaches again.
            world.setup.restart_core()
            world.go(10)
            expect(phone.state):eq("attached")
            expect(world.session().cell):eq(phone.cell)
            expect(world.at()):same(both(phone))
            expect(world.net.errors):same {}
        end)
    end)

    describe("which use one cell", function()
        it("move to another within a second of losing theirs, and lose nothing", function()
            local world = moving({ 0, 60 }, { speed = 5, two_links = false })
            local phone = world.phone
            expect(phone:info().second):eq(nil)
            world.go(1)
            local events, from, lost_cell = #phone.events, world.sent + 1, phone.cell
            world.hidden[lost_cell] = true
            world.go(1.3)
            expect(phone.cell ~= lost_cell):eq(true)
            expect(phone:info().fading):eq(nil)
            expect(kinds_since(phone, events)):same { handover = 1 }
            world.go(2)
            -- What was sent while the cell was gone already, each way, came too: once.
            local longest, lost, twice = world.delivery(from)
            expect({ lost, twice }):same { 0, 0 }
            expect(longest < 1.5):describe("Took " .. longest):eq(true)
            -- And it doesn't go back for the signal the lost cell had.
            expect(phone.cell ~= lost_cell):eq(true)
            expect(world.at()):same { phone.cell }
        end)

        it("give a network which takes long to answer longer", function()
            local world = moving({ 0, 60 }, { speed = 5, two_links = false })
            local phone = world.phone
            -- The air is busy: every frame takes most of a second.
            world.net.latency.air = 0.45
            world.go(5)
            -- (It may have thought so once, before it knew.)
            local events = #phone.events
            world.go(8)
            expect(kinds_since(phone, events)):same {}
            expect(phone:info().fading):eq(nil)
        end)

        it("ask cells again which were hidden a moment ago", function()
            local world = moving({ 0, 50 }, { speed = 3, two_links = false })
            local phone, events = world.phone, #world.phone.events
            -- Both go, longer than a phone which stands still waits for an answer.
            world.hidden = { [11] = true, [12] = true }
            world.go(5)
            expect(phone:info().fading):eq(true)
            expect(phone.state):eq("attached")
            -- Then the one which wasn't its own comes back: it's on that as soon as it hears it.
            local own = phone.cell
            world.hidden = { [own] = true }
            world.go(1.5)
            expect(phone.cell ~= own):eq(true)
            expect(phone:info().fading):eq(nil)
            expect(kinds_since(phone, events)):same { handover = 1 }
        end)

        it("don't ask more often than they did when they stand still", function()
            local setup = operator { 0, 60 }
            local phone = setup.add_phone(1, 20)
            setup.net.advance(5)
            local sent, to_cell = 0, phone.to_cell
            function phone.to_cell(...)
                sent = sent + 1
                return to_cell(...)
            end
            setup.net.advance(60)
            expect(phone:moving()):eq(false)
            expect(phone:info().second):eq(nil)
            -- It asks whether its cell knows it every 5 seconds.
            expect(sent <= 13):describe("Sent " .. sent):eq(true)
        end)
    end)

    it("are handed over as before between older cells, or with an older core", function()
        for _, older in ipairs { "cells", "core" } do
            local world = moving({ 0, 60, 120 }, { speed = 5, two_links = false })
            local phone = world.phone
            local first, asked, events = phone.cell, 0, #phone.events
            if older == "cells" then
                -- The other cells say they speak a version from before phones could use two.
                function phone.version_of() return common.LINKS_VERSION - 1 end
            else
                phone.here.core_version = common.LINKS_VERSION - 1
            end
            local resume = phone.resume
            function phone.resume(...)
                asked = asked + 1
                return resume(...)
            end
            phone:set_two_links(true)
            world.go(12)
            expect(phone:info().second):describe(older):eq(nil)
            expect(asked):describe(older):eq(0)
            expect(phone.state):describe(older):eq("attached")
            expect(phone.cell ~= first):describe(older):eq(true)
            expect(kinds_since(phone, events)):describe(older):same { handover = 1 }
        end
    end)

    it("never use two cells while the computer is a relay, which needs one way to its core", function()
        local world = moving({ 0, 60, 120 }, { speed = 5, two_links = false })
        world.phone.relay = function() return true end
        world.phone:set_two_links(true)
        world.go(6)
        expect(world.phone.state):eq("attached")
        expect(world.phone:info().second):eq(nil)
    end)
end)

describe("Numbers which tell packets that come twice", function()
    local new_duplicates = require "cc.internal.net.cell.common".new_duplicates

    it("say which came already, and remember as many as they're told", function()
        local came = new_duplicates(3)
        expect({ came(1), came(2), came(1), came(3), came(3) }):same { false, false, true, false, true }
        -- A fourth makes the first be forgotten.
        expect({ came(4), came(2), came(1) }):same { false, true, false }
    end)

    it("take anything else for a packet without a number", function()
        local came = new_duplicates(3)
        for _, value in ipairs { "1", {}, true, 1.5, -1, 0 / 0, math.huge, 2 ^ 60 } do
            expect({ came(value), came(value) }):same { false, false }
        end
        expect({ came(nil), came(nil) }):same { false, false }
    end)
end)
