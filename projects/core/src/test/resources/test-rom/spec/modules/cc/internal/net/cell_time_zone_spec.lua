-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[ A network's time zone, which its core tells its cells, they say in their signed system information, and phones set
their clocks by. ]]

describe("A network's time zone", function()
    local common = require "cc.internal.net.cell.common"
    local helpers = require "support.net_helpers"
    local operator = require "support.cell_network".operator
    local wait_until = helpers.wait_until

    -- A phone which notes each time zone its network says, as the net API sets the computer's clock by them.
    local function add_phone(setup, id, position, phone_options)
        local zones = {}
        phone_options = phone_options or {}
        phone_options.on_time_zone = function(minutes) zones[#zones + 1] = minutes end
        local phone, stack = setup.add_phone(id, position, nil, phone_options)
        return phone, zones, stack
    end

    it("is said by its cells, and taken by its phones, once they attach and whenever it changes", function()
        math.randomseed(81)
        local acme = operator({ 0 }, { time_zone = 60 })
        local phone, zones = add_phone(acme, 1, 10)
        acme.net.advance(5)
        expect(phone.state):eq("attached")
        expect(zones):same { 60 }
        expect(phone:info().time_zone):eq(60)

        -- Its administrator changes it: the cell says it at once, and the phone takes it.
        expect(acme.service:request({ op = "time_zone", time_zone = 330 })):same { time_zone = 330 }
        acme.net.advance(3)
        expect(zones):same { 60, 330 }
        expect(acme.service:request({ op = "status" }).time_zone):eq(330)

        -- Saying the same again is nothing new.
        acme.service:request({ op = "time_zone", time_zone = 330 })
        acme.net.advance(3)
        expect(zones):same { 60, 330 }

        -- A time zone which isn't one isn't set.
        for _, bad in ipairs { 7, -780, 900, 0 / 0, "60", true } do
            local reply = acme.service:request({ op = "time_zone", time_zone = bad })
            expect(reply.error):describe(tostring(bad)):eq("A time zone is whole quarter hours from UTC-12:00 to UTC+14:00, such as UTC+01:00 or +5:30")
        end
        expect(acme.service:request({ op = "time_zone" })):same { time_zone = 330 }

        -- With none, the cell says none, and the phone keeps the one it has: it's told nothing.
        expect(acme.service:request({ op = "time_zone", time_zone = false })):same {}
        acme.net.advance(3)
        expect(phone:info().time_zone):eq(nil)
        expect(zones):same { 60, 330 }
        expect(acme.service:request({ op = "status" }).time_zone):eq(nil)
        expect(acme.net.errors):same {}
    end)

    it("is said by cells which join later, and after the core restarts", function()
        math.randomseed(82)
        local acme = operator { 0 }
        local phone, zones = add_phone(acme, 1, 10)
        acme.net.advance(5)
        expect(phone.state):eq("attached")
        -- A network which says no time zone gives its phones none.
        expect(zones):same {}
        expect(phone:info().time_zone):eq(nil)

        acme.service:request({ op = "time_zone", time_zone = -210 })
        acme.restart_core()
        acme.net.advance(15)
        expect(phone.state):eq("attached")
        expect(zones[#zones]):eq(-210)
        expect(acme.net.errors):same {}
    end)

    it("is taken again each time the phone attaches, or moves to another cell", function()
        math.randomseed(83)
        local acme = operator({ 0, 100 }, { time_zone = 120 })
        local phone, zones, stack = add_phone(acme, 1, 10)
        -- (It attaches through the first cell it hears, and may then be handed over to the nearer one.)
        acme.net.advance(8)
        expect(phone.cell):eq(11)
        local told = #zones
        expect(told >= 1):eq(true)
        expect(zones[told]):eq(120)
        acme.net.advance(3)
        expect(#zones):eq(told)

        -- Carried to the other cell: handed over, and told again there.
        acme.positions[stack.id] = 95
        acme.net.advance(10)
        expect(phone.cell):eq(12)
        expect(#zones):eq(told + 1)
        expect(zones[told + 1]):eq(120)
    end)

    it("of the network it roams on is taken, from a partner's cells", function()
        math.randomseed(84)
        local acme = operator({ 0 }, { time_zone = 60 })
        local beta = operator({ 300 }, {
            join = acme, name = "BETA", core_id = 51, core_host = 2, cell_base = 20, prefix = "10.65.0.0/16",
            time_zone = 540,
        })
        acme.roam_on(beta)
        local phone, zones = add_phone(acme, 1, 310, { partners = { BETA = beta.signing_public } })
        acme.net.advance(5)
        expect(phone.state):eq("attached")
        expect(phone:roaming()):eq(true)
        expect(zones):same { 540 }
    end)

    it("is each network's own, on a cell which several share", function()
        math.randomseed(85)
        local acme = operator({ 0 }, { time_zone = 60 })
        local beta = operator({ 300 }, {
            join = acme, name = "BETA", core_id = 51, core_host = 2, cell_base = 20, prefix = "10.65.0.0/16",
            time_zone = -300,
        })
        local site = acme.towers[1]
        wait_until(acme.net, function() return site.tower ~= nil end, 10, "Starting the cell")
        acme.add_core(1, beta)
        wait_until(acme.net, function() return site.tower.links.BETA ~= nil end, 15, "Serving BETA")
        local acme_phone, acme_zones = add_phone(acme, 1, 10)
        local beta_phone, beta_zones = add_phone(beta, 2, 10)
        wait_until(acme.net, function()
            return acme_phone.state == "attached" and beta_phone.state == "attached"
        end, 10, "Attaching")
        acme.net.advance(2)
        expect({ acme_phone.cell, beta_phone.cell }):same { 11, 11 }
        expect(acme_zones):same { 60 }
        expect(beta_zones):same { -300 }
    end)

    it("is only taken from system information which checks out", function()
        math.randomseed(86)
        local acme = operator({ 0 }, { time_zone = 60 })
        local phone, zones, stack = add_phone(acme, 1, 10)
        acme.net.advance(5)
        expect(zones):same { 60 }

        -- Someone sends system information in the cell's name, saying another time zone, which they can't sign.
        local captured
        local beacon = acme.towers[1].tower
        local sib = common.make_sib({
            cell = beacon.id, area = beacon.area, load = 0, time = acme.now(), ul = beacon.ul, interval = beacon.interval,
            networks = { {
                network = "ACME", certificate = beacon.links.ACME.certificate, carriers = beacon.links.ACME.carriers,
                time_zone = 600,
            }, },
            sign = function() return ("x"):rep(64) end,
        })
        for t = 0, 3 do
            stack:schedule(t, function()
                acme.inject(stack, { net = 1, src = beacon.id, dst = -1, type = common.FRAME, body = sib })
            end)
        end
        acme.net.advance(5)
        expect(phone.cell):eq(beacon.id)
        expect(phone:info().time_zone):eq(60)
        expect(zones):same { 60 }

        -- And one signed for a time zone can't be made to say another.
        captured = nil
        local send_frame = beacon.stack.send_frame
        beacon.stack.send_frame = function(self, interface, dst, kind, body, ...)
            if kind == common.FRAME and type(body) == "table" and body.op == "sib" then captured = body end
            return send_frame(self, interface, dst, kind, body, ...)
        end
        acme.net.advance(2)
        beacon.stack.send_frame = send_frame
        expect(captured.networks[1].tz):eq(60)
        local altered = helpers.copy(captured)
        altered.networks[1].tz = 600
        acme.inject(stack, { net = 1, src = beacon.id, dst = -1, type = common.FRAME, body = altered })
        acme.net.advance(1)
        expect(phone:info().time_zone):eq(60)
        expect(zones):same { 60 }
    end)
end)
