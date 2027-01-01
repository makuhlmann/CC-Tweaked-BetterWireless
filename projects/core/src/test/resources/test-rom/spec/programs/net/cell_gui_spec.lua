-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

local with_window = require "test_helpers".with_window

describe("The cell program's GUI", function()
    --[[ Put a made-up phone behind net.cell: one which is attached to ACME, with the number 0042. Tests change its
    `info`, `messages` and `networks`, and read what was asked of it from `sent`, `read`, `deleted`, `chosen` and
    `enabled`. Timers are made up too, so tests choose when they go off. ]]
    local function fake_phone(info)
        local phone = {
            info = info or {
                state = "attached", enabled = true, network = "ACME", serving_network = "ACME", signal = -75,
                roaming = false, selection = "auto", subscriber = { id = "ACME-0042", number = "0042" },
                address = "10.64.0.2", heard = {}, events = {},
            },
            messages = {}, networks = {}, sent = {}, read = {}, deleted = {}, chosen = {}, enabled = {}, timers = {},
            bands = {}, pins = {}, powers = {}, two_links = {}, auto_time_zones = {}, time_zones = {}, time_zone = 0,
            -- A pocket computer's modem, at the phone's default.
            power = { default = 23, device = "pocket computer", kind = "wireless", now = 23, least = -30, most = 23 },
        }

        if not crypto then stub(_G, "crypto", {}) end
        if not enclave then stub(_G, "enclave", {}) end
        -- No clock in the status bar, unless a test gives the time (`phone.time`, in hours).
        stub(os, "time", function() return phone.time end)
        stub(net.cell, "listen", function() return true end)
        stub(net.cell, "info", function()
            phone.info.unread = 0
            for _, message in ipairs(phone.messages) do
                if message.from and message.read == false then phone.info.unread = phone.info.unread + 1 end
            end
            return phone.info
        end)
        stub(net.cell, "messages", function()
            local list = {}
            for i, message in ipairs(phone.messages) do
                list[i] = {}
                for k, v in pairs(message) do list[i][k] = v end
            end
            return list
        end)
        stub(net.cell, "markRead", function(n)
            phone.read[#phone.read + 1] = n
            for _, message in ipairs(phone.messages) do
                if message.n == n then message.read = true end
            end
            return 1
        end)
        stub(net.cell, "deleteMessage", function(n)
            phone.deleted[#phone.deleted + 1] = n
            for i, message in ipairs(phone.messages) do
                if message.n == n then table.remove(phone.messages, i) break end
            end
            return true
        end)
        stub(net.cell, "send", function(number, text)
            phone.sent[#phone.sent + 1] = { number, text }
            if phone.refuse then return nil, phone.refuse end
            return true, 7
        end)
        stub(net.cell, "networks", function() return phone.networks end)
        stub(net.cell, "setNetwork", function(name)
            phone.chosen[#phone.chosen + 1] = name
            if phone.refuse_network then return nil, phone.refuse_network end
            for _, network in ipairs(phone.networks) do network.selected = network.name == name end
            phone.info.selection = name
            return true
        end)
        stub(net.cell, "setBands", function(list)
            phone.bands[#phone.bands + 1] = list or "any"
            if phone.refuse then return nil, phone.refuse end
            phone.info.bands = list and #list < 7 and list or nil
            return true
        end)
        stub(net.cell, "pinCell", function(cell)
            phone.pins[#phone.pins + 1] = cell or "none"
            if phone.refuse then return nil, phone.refuse end
            phone.info.pinned = cell
            return true
        end)
        stub(net.cell, "transmitPower", function() return phone.power end)
        stub(net.cell, "setPower", function(power)
            phone.powers[#phone.powers + 1] = power or "default"
            if phone.refuse then return nil, phone.refuse end
            phone.power.power = power
            return true
        end)
        stub(net.cell, "setTwoLinks", function(enabled)
            phone.two_links[#phone.two_links + 1] = enabled
            if phone.refuse then return nil, phone.refuse end
            phone.info.two_links = enabled
            return true
        end)
        stub(net.cell, "setAutoTimeZone", function(enabled)
            phone.auto_time_zones[#phone.auto_time_zones + 1] = enabled
            phone.info.auto_time_zone = enabled
            return true
        end)
        -- The computer's time zone, as os.setTimeZone keeps it.
        stub(os, "getTimeZone", function() return phone.time_zone end)
        stub(os, "setTimeZone", function(zone)
            phone.time_zones[#phone.time_zones + 1] = zone or "none"
            phone.time_zone = zone or 0
        end)
        stub(net.cell, "setEnabled", function(enabled)
            phone.enabled[#phone.enabled + 1] = enabled
            if enabled and phone.no_modem then return nil, "This needs a wireless modem" end
            phone.info.enabled, phone.info.state = enabled, enabled and "attached" or "off"
            return true
        end)

        local next_timer = 1000000
        stub(os, "startTimer", function(seconds)
            next_timer = next_timer + 1
            phone.timers[next_timer] = seconds
            return next_timer
        end)
        stub(os, "cancelTimer", function(id) phone.timers[id] = nil end)

        return phone
    end

    --[[ Run the cell program on a screen of some size, and give a function the means to use it: to send it events,
    press keys and type, and to read the screen. `options` may have `width` and `height` (a pocket computer's if not
    given), `basic` for a screen without colours, and `args`, the program's arguments (`gui` if not given). ]]
    local function run(phone, options, body)
        with_window(options.width or 26, options.height or 20, function()
            local screen = term.current()
            if options.basic then
                local basic = setmetatable({}, { __index = screen })
                function basic.isColour() return false end
                basic.isColor = basic.isColour
                term.redirect(basic)
            end

            local result
            local co = coroutine.create(function(...) result = shell.run(...) end)
            local app = { screen = screen }

            function app.line(y)
                return (screen.getLine(y):gsub(" +$", ""))
            end
            function app.fg(y) return (select(2, screen.getLine(y))) end
            function app.bg(y) return (select(3, screen.getLine(y))) end
            function app.lines(from, to)
                local lines = {}
                for y = from, to do lines[#lines + 1] = app.line(y) end
                return lines
            end
            -- The first line with some text on it.
            function app.find(text)
                local _, height = screen.getSize()
                for y = 1, height do
                    if app.line(y):find(text, 1, true) then return y end
                end
                return nil
            end

            -- What's written right across the screen, whichever lines it's broken over.
            function app.says(text)
                local _, height = screen.getSize()
                return table.concat(app.lines(1, height), " "):gsub("%s+", " "):find(text, 1, true) ~= nil
            end
            function app.event(...)
                assert(coroutine.resume(co, ...))
                if coroutine.status(co) == "dead" and result ~= true then
                    error("The program failed:\n" .. table.concat(app.lines(1, 6), "\n"), 0)
                end
            end
            function app.key(...)
                for _, key in ipairs({ ... }) do app.event("key", key, false) end
            end
            function app.type(text)
                for char in text:gmatch(".") do app.event("char", char) end
            end
            -- Let every timer which waits for some time go off.
            function app.timers(seconds)
                local due = {}
                for id, time in pairs(phone.timers) do
                    if time == seconds then due[#due + 1] = id end
                end
                table.sort(due)
                for _, id in ipairs(due) do
                    phone.timers[id] = nil
                    app.event("timer", id)
                end
            end
            function app.finished() return coroutine.status(co) == "dead" end

            app.event("/rom/programs/net/cell.lua", table.unpack(options.args or { "gui" }))
            body(app)
        end)
    end

    local function message_fixture()
        local now = os.epoch("utc")
        return {
            { n = 1, from = "0007", text = "Old news", time = now - 3 * 24 * 3600 * 1000, read = true },
            { n = 2, to = "0007", text = "On my way", time = now, status = "sent" },
            { n = 3, from = "0100", text = "Meet at the station at noon, by the big clock", time = now, read = false },
        }
    end

    local function network_fixture()
        return {
            { name = "ACME", kind = "home", allowed = true, signal = -65, serving = true, selected = false },
            { name = "BETA", kind = "partner", allowed = true, signal = -85, serving = false, selected = false },
            { name = "GAMMA", kind = "other", allowed = false, serving = false, selected = false },
        }
    end

    describe("whatever happens", function()
        -- Random numbers which are the same each time the tests run.
        local function random_numbers(seed)
            local state = seed
            return function(low, high)
                state = (state * 1103515245 + 12345) % 2147483648
                return low + math.floor(state / 2147483648 * (high - low + 1))
            end
        end

        local KEYS = {
            keys.up, keys.down, keys.left, keys.right, keys.enter, keys.numPadEnter, keys.backspace, keys.tab, keys.home,
            keys["end"], keys.delete, keys.pageUp, keys.pageDown, keys.a, keys.f1,
        }
        local STATES = { "none", "off", "inactive", "activating", "searching", "attaching", "attached", "rejected", "odd" }
        local TEXTS = {
            "", " ", "Hello", "\n\n\n", "one\ntwo\n\nthree\n", ("x"):rep(1000), ("word "):rep(200), "tab\there\0nul\255",
            ("\n"):rep(60) .. "end", "   leading and trailing   ",
        }
        local NAMES = { "ACME", "B", ("LONGNAME"):rep(4), "A-1" }
        local CHARS = "qQrRdDxy 0123456789"

        -- Use the menus at random on a screen of some size, with a phone which changes at random, and say what was
        -- done if anything fails.
        local function storm(width, height, seed, count)
            local random = random_numbers(seed)
            local function pick(list) return list[random(1, #list)] end

            local phone = fake_phone()
            phone.messages, phone.networks = message_fixture(), network_fixture()
            local done = {}
            local function note(...) done[#done + 1] = table.concat({ ... }, " ") end

            local function change_phone()
                local info = phone.info
                info.state = pick(STATES)
                info.enabled = info.state ~= "off"
                info.network = random(1, 5) > 1 and pick(NAMES) or nil
                info.serving_network = random(1, 4) > 1 and pick(NAMES) or nil
                info.signal = random(1, 5) > 1 and -random(40, 130) or nil
                info.roaming = random(1, 2) == 1
                info.selection = random(1, 3) == 1 and pick(NAMES) or "auto"
                info.subscriber = random(1, 4) > 1 and { id = "ACME-1", number = pick { "1", ("9"):rep(30) } } or nil
                info.rejected = random(1, 3) == 1 and "Not allowed here, for a reason which goes on and on" or nil
                phone.refuse = random(1, 4) == 1 and "No service" or nil
                phone.no_modem = random(1, 4) == 1
                -- The cells it hears, for the monitor: some on a band, some only carrying messages; and, maybe, the
                -- strongest, as a phone without a SIM shows it.
                info.heard = {}
                for i = 1, random(0, 6) do
                    info.heard[i] = {
                        id = random(1, 999), network = pick(NAMES), signal = -random(40, 130) - random(0, 9) / 10,
                        age = random(0, 30), fresh = random(1, 4) > 1, serving = random(1, 6) == 1,
                        verified = ({ true, false, nil })[random(1, 3)],
                        band = random(1, 3) > 1 and pick { "b20", "b3", "b1", "b28", "b31" } or nil,
                        service = random(1, 4) == 1 and "sms" or nil,
                    }
                end
                info.strongest = random(1, 3) == 1 and (info.heard[1] or { id = 5, network = pick(NAMES), signal = -77 }) or nil

                phone.networks = {}
                for i = 1, random(0, 12) do
                    phone.networks[i] = {
                        name = pick(NAMES) .. i, kind = pick { "home", "partner", "other" }, allowed = random(1, 2) == 1,
                        signal = random(1, 3) > 1 and -random(40, 130) or nil, serving = random(1, 4) == 1,
                        selected = random(1, 4) == 1,
                    }
                end
                note("phone", info.state, tostring(info.network), #phone.networks)
            end

            local function add_message()
                local n = 0
                for _, message in ipairs(phone.messages) do n = math.max(n, message.n) end
                local message = { n = n + 1, text = pick(TEXTS), time = random(1, 4) > 1 and os.epoch("utc") or nil }
                if random(1, 2) == 1 then
                    message.from, message.read = pick { "0100", ("7"):rep(40) }, random(1, 3) == 1
                else
                    message.to, message.status = "0007", pick { "waiting", "sending", "sent", "failed" }
                    message.error = random(1, 2) == 1 and "Nobody has that number" or nil
                end
                phone.messages[#phone.messages + 1] = message
                while #phone.messages > 30 do table.remove(phone.messages, 1) end
                note("message", message.n)
            end

            -- The menus are started again whenever they're quit, until enough has been done.
            local left = count
            local function session(app)
                note("start")
                while left > 0 do
                    if app.finished() then return end
                    left = left - 1
                    local w, h = app.screen.getSize()
                    local kind = random(1, 26)
                    if kind <= 7 then
                        local key, held = pick(KEYS), random(1, 6) == 1
                        note("key", keys.getName(key), tostring(held))
                        app.event("key", key, held)
                    elseif kind <= 10 then
                        local at = random(1, #CHARS)
                        note("char", CHARS:sub(at, at))
                        app.event("char", CHARS:sub(at, at))
                    elseif kind == 11 then
                        note("paste")
                        app.event("paste", pick(TEXTS))
                    elseif kind <= 14 then
                        local button, x, y = random(1, 3), random(0, w + 1), random(0, h + 1)
                        -- Half the clicks are ones a user might make: with the left button, where lists have their rows.
                        if random(1, 2) == 1 then button, x, y = 1, random(1, math.min(w, 10)), random(1, math.min(h, 9)) end
                        note("click", button, x, y)
                        app.event("mouse_click", button, x, y)
                        if not app.finished() then app.event("mouse_up", button, x, y) end
                    elseif kind == 15 then
                        note("drag")
                        app.event("mouse_drag", 1, random(0, w + 1), random(0, h + 1))
                    elseif kind == 16 then
                        local by = random(1, 2) * 2 - 3
                        note("scroll", by)
                        app.event("mouse_scroll", by, random(1, w), random(1, h))
                    elseif kind == 17 then
                        local new_w, new_h = math.max(1, w + random(-3, 3)), math.max(1, h + random(-3, 3))
                        note("resize", new_w, new_h)
                        app.screen.reposition(1, 1, new_w, new_h)
                        app.event("term_resize")
                    elseif kind == 18 then
                        change_phone()
                        app.event("cell_state", phone.info.state)
                    elseif kind == 19 then
                        add_message()
                        app.event("cell_message", "0100", "text")
                    elseif kind == 20 then
                        if #phone.messages > 0 then table.remove(phone.messages, random(1, #phone.messages)) end
                        note("messages")
                        app.event("cell_messages")
                    elseif kind == 21 then
                        local taken = random(1, 2) == 1
                        note("sent", tostring(taken))
                        app.event("cell_sent", pick { 7, 8 }, taken, not taken and random(1, 2) == 1 and "Nobody has that number" or nil)
                    elseif kind <= 23 then
                        local ids = {}
                        for id in pairs(phone.timers) do ids[#ids + 1] = id end
                        table.sort(ids)
                        if #ids > 0 then
                            local id = pick(ids)
                            note("timer", phone.timers[id])
                            phone.timers[id] = nil
                            app.event("timer", id)
                        end
                    elseif kind == 24 then
                        -- Deleting takes two steps, which seldom follow each other by chance.
                        note("delete")
                        app.event("char", "d")
                        if not app.finished() then app.event("key", keys.enter, false) end
                    elseif kind == 25 then
                        -- Wherever the menus have got to, terminating ends them, and they start from the top again.
                        break
                    else
                        note("other event")
                        app.event(pick { "redstone", "modem_message", "timer", "net_cell" }, random(1, 100))
                    end
                end
                if not app.finished() then
                    note("terminate")
                    app.event("terminate")
                end
                if not app.finished() then error("Still running after it was terminated", 0) end
            end
            local ok, err = pcall(function()
                while left > 0 do run(phone, { width = width, height = height }, session) end
            end)
            if not ok then
                local from = math.max(1, #done - 25)
                error(("%s\n%dx%d, seed %d, after %d things, the last being:\n%s"):format(
                    tostring(err), width, height, seed, #done, table.concat(done, "\n", from)), 0)
            end
            return phone
        end

        for _, size in ipairs { { 26, 20 }, { 51, 19 }, { 80, 30 }, { 12, 6 }, { 7, 4 }, { 3, 2 }, { 1, 1 } } do
            it(("the menus keep going, on a screen of %d by %d"):format(size[1], size[2]), function()
                local reached = { sent = 0, read = 0, deleted = 0, chosen = 0, enabled = 0 }
                -- Screens worth the name get more, as there's more to reach on them.
                local usable = size[1] >= 26
                for seed = 1, 6 do
                    -- Each storm takes a while, and a computer which doesn't yield for long is stopped.
                    if seed > 1 then require("support.yield")() end
                    local phone = storm(size[1], size[2], seed * 7919 + size[1], usable and 500 or 300)
                    for what, count in pairs(reached) do reached[what] = count + #phone[what] end
                end
                -- There, all this gets as far as each thing the menus can do. If it stops doing so, the menus have
                -- changed, and the storm needs to be steered to them again.
                if usable then
                    for what, count in pairs(reached) do
                        if count == 0 then fail(("The storm never got as far as %s"):format(what)) end
                    end
                end
            end)
        end
    end)

    describe("status bar", function()
        it("shows the network and its signal", function()
            run(fake_phone(), {}, function(app)
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.bg(1)):eq(("7"):rep(26))
                -- The bars which aren't lit are dimmer.
                expect(app.fg(1):sub(20, 25)):eq("000080")
                -- The menu starts on the next line.
                expect(app.line(2)):eq("Phone             No. 0042")
            end)
        end)

        it("is what \"cell\" alone shows", function()
            run(fake_phone(), { args = {} }, function(app)
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.line(2)):eq("Phone             No. 0042")
            end)
        end)

        it("fills a normal computer's screen", function()
            run(fake_phone(), { width = 51, height = 19 }, function(app)
                expect(app.line(1)):eq(" ACME" .. (" "):rep(36) .. "\25\24 [|||.]")
                expect(app.bg(1)):eq(("7"):rep(51))
                expect(app.line(2)):eq("Phone" .. (" "):rep(38) .. "No. 0042")
            end)
        end)

        it("is dark grey, with or without colours", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, { basic = true }, function(app)
                expect(app.line(1)):eq(" ACME 1 new msg \25\24 [|||.]")
                expect(app.bg(1)):eq(("7"):rep(26))
                -- The arrows are grey: nothing went either way.
                expect(app.fg(1)):eq(("0"):rep(16) .. "88" .. ("0"):rep(5) .. "800")
                -- The menu has no colours either.
                expect(app.fg(2):sub(1, 5)):eq("00000")
            end)

            run(phone, { basic = true, width = 51, height = 19 }, function(app)
                expect(app.line(1)):eq(" ACME" .. (" "):rep(16) .. "1 new msg" .. (" "):rep(11) .. "\25\24 [|||.]")
                expect(app.bg(1)):eq(("7"):rep(51))
            end)
        end)

        it("says when the phone is searching", function()
            local phone = fake_phone()
            phone.info.state, phone.info.signal, phone.info.serving_network = "searching", nil, nil
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" Searching...      [....]")
            end)
            run(phone, { width = 51, height = 19 }, function(app)
                expect(app.line(1)):eq(" Searching..." .. (" "):rep(31) .. "[....]")
            end)
        end)

        it("says when the phone has no service, or was rejected", function()
            local bar = require "cc.internal.net.cell.bar"
            local info = { state = "searching", network = "ACME", unread = 0 }
            expect((bar.line(info, 26, true, false))):eq(" Searching...      [....] ")
            expect((bar.line(info, 26, true, true))):eq(" No service        [....] ")
            -- The cells around are newer than the phone.
            info.newer = true
            expect((bar.line(info, 26, true, true))):eq(" Phone too old     [....] ")
            info.newer = nil
            info.state = "rejected"
            expect((bar.line(info, 26, false))):eq(" Rejected          [....] ")
            info.state = "attaching"
            expect((bar.line(info, 26, false))):eq(" Connecting...     [....] ")

            -- Its cell has gone quiet for now: the network stays, with no bars, as the phone isn't searching yet.
            info = { state = "attached", network = "ACME", signal = -65, roaming = true, serving_network = "BETA", unread = 0 }
            expect((bar.line(info, 26, true))):eq(" BETA            R [||||] ")
            info.fading = true
            expect((bar.line(info, 26, true))):eq(" BETA            R [....] ")

            -- Without a SIM, listening for cells: the strongest cell's signal.
            info = { state = "inactive", enabled = true, unread = 0, strongest = { id = 11, network = "ACME", signal = -65 } }
            expect((bar.line(info, 26, true))):eq(" No SIM            [||||] ")
            info.strongest = nil
            expect((bar.line(info, 26, true))):eq(" No SIM            [....] ")
        end)

        it("draws a weaker modem's bars for what it hears", function()
            local bar = require "cc.internal.net.cell.bar"
            -- A placed computer's modem: four bars from -70 dBm, and one from -100, the weakest it hears.
            local placed = {}
            for i, signal in ipairs { -70, -71, -80.5, -100, -101 } do placed[i] = bar.signal_bars(signal) end
            expect(placed):same { 4, 3, 2, 1, 0 }
            expect(bar.signal_bars(-70, -100)):eq(4)

            -- A pocket computer's hears 7 dB less, so each bar is 7 dB higher: the last goes as it stops hearing.
            local pocket = {}
            for i, signal in ipairs { -63, -64, -73.5, -93, -94 } do pocket[i] = bar.signal_bars(signal, -93) end
            expect(pocket):same { 4, 3, 2, 1, 0 }

            local info = { state = "attached", network = "ACME", signal = -68, serving_network = "ACME", unread = 0 }
            expect((bar.line(info, 26, true))):eq(" ACME" .. (" "):rep(14) .. "[||||] ")
            info.sensitivity = -93
            expect((bar.line(info, 26, true))):eq(" ACME" .. (" "):rep(14) .. "[|||.] ")
        end)

        it("marks roaming", function()
            local phone = fake_phone()
            phone.info.roaming, phone.info.serving_network, phone.info.signal = true, "BETA", -95
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" BETA         R \25\24 [|...]")
            end)
            run(phone, { width = 51, height = 19, basic = true }, function(app)
                expect(app.line(1)):eq(" BETA" .. (" "):rep(34) .. "R \25\24 [|...]")
            end)
        end)

        it("names the SIM's own network on one the phone treats as its own", function()
            local phone = fake_phone()
            phone.info.serving_network, phone.info.equivalent = "BETA", { BETA = true }
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
            end)
        end)

        it("counts new messages", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" ACME 1 new msg \25\24 [|||.]")
                -- The notice stands out.
                expect(app.fg(1):sub(7, 15)):eq(("4"):rep(9))

                phone.messages[1].read, phone.messages[4] = false, { n = 4, from = "0100", text = "Hi", time = 0, read = false }
                app.event("cell_message", "0100", "Hi")
                expect(app.line(1)):eq(" ACM 3 new msgs \25\24 [|||.]")
            end)
            run(phone, { width = 51, height = 19 }, function(app)
                expect(app.line(1)):eq(" ACME" .. (" "):rep(15) .. "3 new msgs" .. (" "):rep(11) .. "\25\24 [|||.]")
            end)
        end)

        it("cuts a long name short to fit the rest in", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            phone.messages[1].read, phone.messages[2] = false, { n = 2, from = "0100", text = "Hi", time = 0, read = false }
            phone.info.roaming, phone.info.serving_network = true, "LONGNETWORKNAME"
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" LONG 3 new msgs R [|||.]")
            end)
            run(phone, { width = 51, height = 19 }, function(app)
                expect(app.line(1)):eq(" LONGNETWORKNAME    3 new msgs" .. (" "):rep(9) .. "R \25\24 [|||.]")
            end)

            -- Without a notice, the name has the room.
            phone.messages = {}
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" LONGNETWORKN R \25\24 [|||.]")
            end)
        end)

        it("shows the time of day in the world, until there's a new message", function()
            local phone = fake_phone()
            phone.time = 13.5
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" ACME     13:30 \25\24 [|||.]")
                expect(app.fg(1):sub(11, 15)):eq("88888")
                -- Time passes.
                phone.time = 6.25
                app.timers(2)
                expect(app.line(1)):eq(" ACME      6:15 \25\24 [|||.]")
                phone.messages = { { n = 1, from = "0007", text = "Hello", time = os.epoch("utc"), read = false } }
                app.event("cell_message", "0007", "Hello", 1)
                expect(app.line(1)):eq(" ACME 1 new msg \25\24 [|||.]")
            end)
        end)

        it("never draws wider than the screen", function()
            local bar = require "cc.internal.net.cell.bar"
            local info = { state = "attached", network = "ACME", serving_network = "ACME", signal = -60, roaming = true, unread = 12 }
            for width = 1, 60 do
                local text, fg, bg = bar.line(info, width, true)
                expect({ #text, #fg, #bg }):same { width, width, width }
            end
            -- The time is in the middle when there are no new messages, where there's room beside the name.
            info.unread = 0
            expect({ bar.line(info, 26, true, false, "6:05") }):same {
                " ACME      6:05  R [||||] ", "00000000000888800000000000", ("7"):rep(26),
            }
            expect((bar.line(info, 21, true, false, "18:45"))):eq(" ACME 18:45 R [||||] ")
            expect((bar.line(info, 20, true, false, "18:45"))):eq(" ACME      R [||||] ")
            info.unread = 2
            expect((bar.line(info, 26, true, false, "6:05"))):eq(" ACME 2 new msgs R [||||] ")
            info.unread = 12
            expect((bar.line(info, 15, true))):eq(" ACME R [||||] ")
            expect((bar.line(info, 11, true))):eq(" ACME      ")
            expect((bar.line(info, 7, true))):eq(" ACME  ")
        end)

        it("says SMS before the bars on a cell which only carries messages, and before R when roaming", function()
            local bar = require "cc.internal.net.cell.bar"
            local info = {
                state = "attached", network = "ACME", serving_network = "ACME", signal = -60, messages_only = true, unread = 0,
            }
            -- The network's name stands alone.
            expect((bar.line(info, 26, true))):eq(" ACME          SMS [||||] ")
            expect((bar.line(info, 26, true, false, "6:05"))):eq(" ACME     6:05 SMS [||||] ")

            info.roaming, info.serving_network = true, "BETA"
            expect({ bar.line(info, 26, true, false, "6:05") }):same {
                " BETA   6:05 SMS R [||||] ", "00000000888800000000000000", ("7"):rep(26),
            }
            expect((bar.line(info, 16, true))):eq(" B SMS R [||||] ")
            expect((bar.line(info, 15, true))):eq(" BETA          ")
            for width = 1, 60 do
                local text, fg, bg = bar.line(info, width, true, false, "18:45")
                expect({ #text, #fg, #bg }):same { width, width, width }
            end

            -- Roaming alone, as before; and neither once the phone isn't attached.
            info.messages_only = nil
            expect((bar.line(info, 26, true))):eq(" BETA            R [||||] ")
            info.messages_only, info.state = true, "searching"
            expect((bar.line(info, 26, true))):eq(" Searching...      [....] ")
        end)

        it("shows arrows for packets, lit while some went that way lately", function()
            local bar = require "cc.internal.net.cell.bar"
            local info = {
                state = "attached", network = "ACME", serving_network = "ACME", signal = -60, address = "10.64.0.2", unread = 0,
            }
            -- Down then up, between the indicators and the bars: grey until a packet goes that way.
            expect({ bar.line(info, 26, true) }):same {
                " ACME           \25\24 [||||] ", ("0"):rep(16) .. "88" .. ("0"):rep(8), ("7"):rep(26),
            }
            local function arrows()
                local _, fg = bar.line(info, 26, true)
                return fg:sub(17, 18)
            end
            info.received_age = 0.5
            expect(arrows()):eq("08")
            info.sent_age = 1.9
            expect(arrows()):eq("00")
            -- Until the bar looks again.
            info.received_age = 2.5
            expect(arrows()):eq("80")

            -- After R when roaming.
            info.roaming, info.serving_network = true, "BETA"
            expect((bar.line(info, 26, true))):eq(" BETA         R \25\24 [||||] ")

            -- Not on a cell which only carries messages, nor without an address, nor while not attached.
            info.roaming, info.serving_network, info.messages_only = nil, "ACME", true
            expect((bar.line(info, 26, true))):eq(" ACME          SMS [||||] ")
            info.messages_only, info.address = nil, nil
            expect((bar.line(info, 26, true))):eq(" ACME              [||||] ")
            info.address, info.state = "10.64.0.2", "searching"
            expect((bar.line(info, 26, true))):eq(" Searching...      [....] ")

            -- On a narrow screen, they make way for new messages, where those wouldn't fit otherwise.
            info.state, info.unread, info.roaming, info.serving_network = "attached", 3, true, "LONGNETWORKNAME"
            expect((bar.line(info, 26, true))):eq(" LONG 3 new msgs R [||||] ")
            expect((bar.line(info, 51, true))):str_match("3 new msgs +R \25\24 %[||||%] $")
            -- Where they fit, the name makes way instead, as it does for new messages anyway.
            info.roaming = nil
            expect((bar.line(info, 26, true))):eq(" ACM 3 new msgs \25\24 [||||] ")
        end)

        it("follows the signal", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                phone.info.signal = -95
                app.timers(2)
                expect(app.line(1)):eq(" ACME           \25\24 [|...]")

                phone.info.state, phone.info.signal, phone.info.serving_network = "searching", nil, nil
                app.event("cell_state", "searching")
                expect(app.line(1)):eq(" Searching...      [....]")
            end)
        end)

        it("isn't there while cell service is off", function()
            local phone = fake_phone()
            phone.info.state, phone.info.enabled = "off", false
            run(phone, {}, function(app)
                -- The menu has the top line.
                expect(app.line(1)):eq("Phone             No. 0042")
                expect(app.bg(1)):eq(("f"):rep(26))
                expect(app.line(3)):eq(" Messages")
                expect(app.line(20)):eq("Enter: choose  Q: quit")

                -- Nor does it come with the timer.
                app.timers(2)
                expect(app.line(1)):eq("Phone             No. 0042")

                -- It comes back with the service.
                phone.info.state, phone.info.enabled = "searching", true
                app.event("cell_state", "searching")
                expect(app.line(1)):eq(" Searching...      [....]")
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.line(4)):eq(" Messages")
                expect(app.line(20)):eq("Enter: choose  Q: quit")

                -- And goes with it.
                phone.info.state, phone.info.enabled = "off", false
                app.event("cell_state", "off")
                expect(app.line(1)):eq("Phone             No. 0042")
                expect(app.line(20)):eq("Enter: choose  Q: quit")
            end)
        end)

        it("isn't there without a SIM, unless it listens for cells", function()
            local phone = fake_phone({ state = "none", enabled = false, selection = "auto", roaming = false })
            run(phone, {}, function(app)
                expect(app.lines(1, 5)):same { "Phone", "", " Cell service: Off", " Monitor", " Quit" }
                expect(app.lines(17, 20)):same {
                    "No SIM. Activate one with:",
                    "cell activate <network>",
                    "<code>",
                    "Enter: choose  Q: quit",
                }

                -- A computer which only listens for cells for now, as the monitor makes it, has no bar either.
                phone.info.state = "inactive"
                app.event("cell_state", "inactive")
                expect(app.lines(1, 5)):same { "Phone", "", " Cell service: Off", " Monitor", " Quit" }

                -- Told to listen for cells, it has one: no SIM, and the strongest cell's signal.
                phone.info.enabled, phone.info.strongest = true, { id = 11, network = "ACME", signal = -85 }
                app.event("cell_state", "inactive")
                expect(app.lines(1, 4)):same { " No SIM            [||..]", "Phone", "", " Cell service: On" }
                phone.info.strongest = nil
                app.timers(2)
                expect(app.line(1)):eq(" No SIM            [....]")

                -- Once it's activated, there's everything else.
                phone.info.state, phone.info.network = "searching", "ACME"
                phone.info.subscriber = { id = "ACME-0042", number = "0042" }
                app.event("cell_state", "searching")
                expect(app.lines(1, 5)):same {
                    " Searching...      [....]", "Phone             No. 0042", "", " Messages", " New message",
                }
            end)
        end)

        it("follows the screen's size", function()
            run(fake_phone(), {}, function(app)
                app.screen.reposition(1, 1, 51, 19)
                app.event("term_resize")
                expect(app.line(1)):eq(" ACME" .. (" "):rep(36) .. "\25\24 [|||.]")
                expect(app.bg(1)):eq(("7"):rep(51))
                expect(app.line(2)):eq("Phone" .. (" "):rep(38) .. "No. 0042")
                expect(app.line(19)):eq("Enter: choose  Q: quit")

                app.screen.reposition(1, 1, 26, 20)
                app.event("term_resize")
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.line(20)):eq("Enter: choose  Q: quit")
            end)
        end)
    end)

    describe("home menu", function()
        it("lists what can be done", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                expect(app.lines(2, 10)):same {
                    "Phone             No. 0042",
                    "",
                    " Messages (1 new)",
                    " New message",
                    " Networks",
                    " Cell service: On",
                    " Advanced settings",
                    " Monitor",
                    " Quit",
                }
                expect(app.line(20)):eq("Enter: choose  Q: quit")
                -- The first is chosen.
                expect({ app.bg(4), app.bg(5) }):same { ("0"):rep(26), ("f"):rep(26) }
            end)
        end)

        it("is moved through with the keys", function()
            run(fake_phone(), {}, function(app)
                app.key(keys.down, keys.down)
                expect({ app.bg(4), app.bg(6) }):same { ("f"):rep(26), ("0"):rep(26) }
                app.key(keys.up)
                expect(app.bg(5)):eq(("0"):rep(26))
                -- Up from the first goes to the last, and down from there to the first again.
                app.key(keys.up, keys.up)
                expect(app.bg(10)):eq(("0"):rep(26))
                app.key(keys.down)
                expect(app.bg(4)):eq(("0"):rep(26))

                -- There's nowhere to go back to, so Left does nothing.
                app.key(keys.left)
                expect(app.line(2)):eq("Phone             No. 0042")

                -- Enter opens what is chosen, and Backspace or Left comes back.
                app.key(keys.down, keys.down, keys.enter)
                expect(app.line(2)):eq("Networks")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.bg(6)):eq(("0"):rep(26))
                app.key(keys.enter)
                expect(app.line(2)):eq("Networks")
                app.key(keys.left)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.finished()):eq(false)
            end)
        end)

        it("doesn't go through screens while a key is held", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter)
                app.event("key", keys.enter, true)
                expect(app.line(2)):eq("Messages             1 new")
                app.event("key", keys.backspace, true)
                expect(app.line(2)):eq("Messages             1 new")
            end)
        end)

        it("is used with the mouse", function()
            run(fake_phone(), {}, function(app)
                -- A click on the bar does nothing, nor does one on an empty line.
                app.event("mouse_click", 1, 3, 1)
                app.event("mouse_click", 1, 3, 12)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.bg(4)):eq(("0"):rep(26))

                -- A click on a line opens it: the menu is one line down the screen.
                app.event("mouse_click", 1, 3, 6)
                expect(app.line(2)):eq("Networks")
                expect(app.line(4)):eq(" *Automatic")
                app.key(keys.backspace)

                app.event("mouse_scroll", 1, 3, 6)
                expect(app.bg(7)):eq(("0"):rep(26))

                app.event("mouse_click", 1, 3, 10)
                expect(app.finished()):eq(true)
            end)
        end)

        it("quits with Q, and leaves the screen clear", function()
            run(fake_phone(), {}, function(app)
                app.type("x")
                expect(app.finished()):eq(false)
                app.type("Q")
                expect(app.finished()):eq(true)
                expect(table.concat(app.lines(1, 20))):eq("")
                expect({ term.getCursorPos() }):same { 1, 1 }
                expect(term.current()):eq(app.screen)
            end)
        end)

        it("quits with Backspace too", function()
            run(fake_phone(), {}, function(app)
                app.event("key", keys.backspace, true)
                expect(app.finished()):eq(false)
                app.key(keys.backspace)
                expect(app.finished()):eq(true)
            end)
        end)

        it("goes back with Q or Backspace from every screen", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                -- The messages, and a conversation, where Q is a letter: Backspace in an empty line goes back.
                app.key(keys.enter)
                expect(app.line(2)):eq("Messages             1 new")
                app.key(keys.enter)
                expect(app.line(2)):eq("0100                  Back")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Messages")
                app.type("Q")
                expect(app.line(2)):eq("Phone             No. 0042")

                -- Asked whether to delete a conversation, Q keeps it, as Backspace does.
                app.key(keys.enter)
                app.type("d")
                expect(app.line(4)):eq("Delete the message with")
                app.type("q")
                expect(app.line(2)):eq("Messages")
                app.type("d")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Messages")
                expect(phone.deleted):same {}
                app.key(keys.backspace)
                expect(app.line(2)):eq("Phone             No. 0042")

                -- The networks.
                app.key(keys.down, keys.down, keys.enter)
                expect(app.line(2)):eq("Networks")
                app.type("q")
                expect(app.line(2)):eq("Phone             No. 0042")

                -- And the monitor.
                app.key(keys["end"], keys.up, keys.enter)
                app.event("cell_state", "attached")
                expect(app.line(2)):str_match("^ Cell monitor")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.finished()):eq(false)
            end)
        end)

        it("doesn't go through screens while Q is held", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                -- A key which is held down types its character again after each key event.
                local function press_q(held)
                    app.event("key", keys.q, held)
                    app.event("char", "q")
                end

                app.key(keys.enter)
                expect(app.line(2)):eq("Messages             1 new")
                press_q(true)
                press_q(true)
                expect(app.line(2)):eq("Messages             1 new")
                press_q(false)
                expect(app.line(2)):eq("Phone             No. 0042")
                press_q(true)
                expect(app.finished()):eq(false)

                -- Nor out of the monitor and the menus.
                app.key(keys["end"], keys.up, keys.enter)
                app.event("cell_state", "attached")
                press_q(true)
                expect(app.line(2)):str_match("^ Cell monitor")
                press_q(false)
                press_q(true)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.finished()):eq(false)
            end)
        end)

        it("stops when it's terminated", function()
            run(fake_phone(), {}, function(app)
                app.key(keys.enter)
                app.event("terminate")
                expect(app.finished()):eq(true)
                expect(app.line(1)):eq("")
                expect(term.current()):eq(app.screen)
            end)
        end)

        it("says why the phone was rejected", function()
            local phone = fake_phone()
            phone.info.state, phone.info.rejected = "rejected", "Unknown subscriber"
            run(phone, {}, function(app)
                expect(app.line(1)):eq(" Rejected          [....]")
                expect(app.lines(18, 19)):same { "Rejected: Unknown", "subscriber" }
            end)
        end)
    end)

    describe("messages", function()
        it("are listed by number, the newest conversation first", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter)
                expect(app.line(2)):eq("Messages             1 new")
                expect(app.line(4)):str_match("^%*0100 %d%d:%d%d Meet at the st$")
                expect(app.line(5)):str_match("^>0007 %d%d:%d%d On my way$")
                expect(app.line(6)):eq("")
                expect(app.lines(18, 20)):same { "* new  ! not sent  N: new", "D: delete", "Q/Backspace: back" }
                -- Listing them doesn't read them.
                expect(phone.read):same {}
                expect(app.line(1)):eq(" ACME 1 new msg \25\24 [|||.]")
            end)

            run(phone, { width = 51, height = 19 }, function(app)
                app.key(keys.enter)
                expect(app.line(4)):str_match("^%*0100 %d%d:%d%d Meet at the station at noon, by the big$")
                expect(app.lines(18, 19)):same { "* new  ! not sent  N: new  D: delete", "Q/Backspace: back" }
            end)
        end)

        it("may be none", function()
            run(fake_phone(), {}, function(app)
                app.key(keys.enter)
                expect(app.lines(2, 4)):same { "Messages", "", "No messages." }
                app.key(keys.enter, keys.down, keys.up)
                app.event("mouse_click", 1, 1, 4)
                expect(app.line(4)):eq("No messages.")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Phone             No. 0042")
            end)
        end)

        it("show a message which arrives", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                app.key(keys.enter)
                phone.messages = message_fixture()
                app.event("cell_message", "0100", "Meet at the station at noon, by the big clock")
                expect(app.line(4)):str_match("^%*0100 ")
                expect(app.line(1)):eq(" ACME 1 new msg \25\24 [|||.]")
            end)
        end)

        it("are a conversation with each number, which opening reads", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter, keys.enter)
                expect(app.lines(2, 4)):same { "0100                  Back", "Meet at the station at", "noon, by the big clock" }
                expect(app.line(5)):str_match("^%d%d:%d%d$")
                expect(app.lines(19, 20)):same { "Enter: send  Tab: choose", "> Write a message" }
                expect(phone.read):same { 3 }
                -- The bar no longer counts it.
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")

                -- Back in the list, it's no longer marked, and isn't read again.
                app.key(keys.backspace)
                expect(app.line(2)):eq("Messages")
                expect(app.line(4)):str_match("^ 0100 ")
                app.key(keys.enter)
                expect(phone.read):same { 3 }

                -- One which arrives while it's open is read at once.
                phone.messages[4] = { n = 4, from = "0100", text = "Still coming?", time = os.epoch("utc"), read = false }
                app.event("cell_message", "0100", "Still coming?")
                expect(app.line(6)):eq("Still coming?")
                expect(phone.read):same { 3, 4 }
            end)
        end)

        it("show those sent on the right, with how they got on", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            local now = os.epoch("utc")
            phone.messages[4] = { n = 4, to = "0007", text = "Nearly there", time = now, status = "sending" }
            phone.messages[5] = { n = 5, to = "0007", text = "Anyone?", time = now, status = "failed", error = "Nobody has that number" }
            phone.messages[6] = { n = 6, to = "0007", text = "Hello?", time = now, status = "waiting" }
            run(phone, {}, function(app)
                app.key(keys.enter)
                expect(app.line(4)):str_match("^>0007 %d%d:%d%d Hello%?$")
                app.key(keys.enter)
                expect(app.line(2)):eq("0007                  Back")
                expect(app.line(3)):eq("Old news")
                expect(app.line(4)):eq(os.date("%d %b", math.floor(phone.messages[1].time / 1000)))
                expect(app.line(5)):eq("                 On my way")
                expect(app.line(6)):str_match("^                %d%d:%d%d Sent$")
                expect(app.line(7)):eq("              Nearly there")
                expect(app.line(8)):str_match("^          %d%d:%d%d Sending%.%.%.$")
                expect(app.line(9)):eq("                   Anyone?")
                expect(app.line(10)):str_match("^%d%d:%d%d Not sent: Nobody has$")
                expect(app.line(11)):eq("               that number")
                expect(app.line(12)):eq("                    Hello?")
                expect(app.line(13)):str_match("^ %d%d:%d%d Waiting for service$")
                -- Nothing here was unread.
                expect(phone.read):same {}

                -- It changes when the network has it.
                phone.messages[4].status = "sent"
                app.event("cell_sent", 9, true)
                expect(app.line(8)):str_match("^                %d%d:%d%d Sent$")
            end)
        end)

        it("send what's written", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter, keys.enter)
                app.type("See you there")
                expect(app.line(20)):eq("> See you there")
                app.key(keys.enter)
                expect(phone.sent):same { { "0100", "See you there" } }
                expect(app.line(20)):eq("> Write a message")

                -- Nothing is sent without a text, and a key held down doesn't send.
                app.key(keys.enter)
                app.type("   ")
                app.key(keys.enter)
                app.type("x")
                app.event("key", keys.enter, true)
                expect(#phone.sent):eq(1)

                -- Why one can't be sent is said, and what was written is kept.
                phone.refuse = "Too many messages are waiting to be sent"
                app.key(keys.enter)
                expect(phone.sent[2]):same { "0100", "   x" }
                expect(app.line(19)):eq("Too many messages are wait")
                expect(app.line(20)):eq(">    x")
                app.type("y")
                expect(app.line(19)):eq("Enter: send  Tab: choose")
            end)
        end)

        it("are edited like any text, with the end of a long one in sight", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter, keys.enter)
                app.type("12")
                app.key(keys.left)
                app.type("0")
                app.key(keys.home, keys.delete, keys["end"])
                app.type("3")
                expect(app.line(20)):eq("> 023")
                app.event("paste", "One\nTwo")
                expect(app.line(20)):eq("> 023One Two")
                app.type((" abcd"):rep(10))
                expect(app.line(20)):eq("> bcd abcd abcd abcd abcd")
                app.key(keys.home)
                expect(app.line(20)):eq("> 023One Two abcd abcd abc")
                -- A message is no longer than the network takes.
                app.event("paste", ("x"):rep(2000))
                app.key(keys.enter)
                expect(#phone.sent[1][2]):eq(1000)
            end)
        end)

        it("are left with Backspace in an empty line, or with Back", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter, keys.enter)
                app.type("ab")
                app.key(keys.backspace, keys.backspace)
                expect(app.line(2)):eq("0100                  Back")
                -- Holding it doesn't leave.
                app.event("key", keys.backspace, true)
                expect(app.line(2)):eq("0100                  Back")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Messages")

                -- Q is a letter here.
                app.key(keys.enter)
                app.type("q")
                expect(app.line(20)):eq("> q")
                app.event("mouse_click", 1, 24, 2)
                expect(app.line(2)):eq("Messages")
            end)
        end)

        it("are chosen with Tab, to delete one or send it again", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            phone.messages[4] = { n = 4, to = "0007", text = "Anyone?", time = os.epoch("utc"), status = "failed", error = "No service" }
            run(phone, {}, function(app)
                app.key(keys.enter, keys.enter)
                expect(app.line(2)):eq("0007                  Back")
                app.key(keys.tab)
                expect(app.line(19)):eq("D: delete  R: resend")
                expect(app.bg(7)):eq(("0"):rep(26))
                expect(app.bg(6)):eq(("f"):rep(26))

                -- One which wasn't sent goes again.
                app.type("r")
                expect(phone.sent):same { { "0007", "Anyone?" } }
                expect(phone.deleted):same { 4 }

                -- That one is gone from here (the network lists the new one), and the one before is chosen. It's
                -- deleted, once that's confirmed: Q and Keep keep it.
                expect(app.bg(5)):eq(("0"):rep(26))
                app.type("d")
                expect(app.lines(2, 4)):same { "0007", "", "Delete this message?" }
                expect(app.line(20)):eq(" Delete   Keep")
                app.type("q")
                app.type("d")
                app.key(keys.right, keys.enter)
                expect(phone.deleted):same { 4 }
                app.type("d")
                app.key(keys.enter)
                expect(phone.deleted):same { 4, 2 }
                expect(app.line(3)):eq("Old news")
                expect(app.line(5)):eq("")

                -- Tab, Q or Backspace go back to writing.
                app.key(keys.tab)
                expect(app.line(19)):eq("Enter: send  Tab: choose")
                app.key(keys.tab)
                app.type("q")
                expect(app.line(19)):eq("Enter: send  Tab: choose")
                expect(app.line(20)):eq("> Write a message")
                app.key(keys.tab, keys.backspace)
                expect(app.line(2)):eq("0007                  Back")
            end)
        end)

        it("scroll when there are many", function()
            local phone = fake_phone()
            for i = 1, 30 do
                phone.messages[i] = { n = i, from = "0100", text = "Number " .. i, time = os.epoch("utc"), read = true }
            end
            run(phone, {}, function(app)
                app.key(keys.enter, keys.enter)
                -- The newest is at the bottom.
                expect(app.line(3)):eq("Number 23")
                expect(app.line(17)):eq("Number 30")
                app.key(keys.up)
                expect(app.line(4)):eq("Number 23")
                -- A page is as many lines as there's room for.
                app.key(keys.pageUp)
                expect(app.line(3)):str_match("^%d%d:%d%d$")
                expect(app.line(4)):eq("Number 15")
                app.event("mouse_scroll", 1, 1, 5)
                expect(app.line(3)):eq("Number 15")
                app.key(keys.pageDown, keys.pageDown)
                expect(app.line(17)):eq("Number 30")
                -- Choosing one keeps it in sight.
                app.key(keys.tab)
                for _ = 1, 20 do app.key(keys.up) end
                expect(app.line(3)):eq("Number 10")
                expect(app.bg(3)):eq(("0"):rep(26))
            end)
        end)

        it("are deleted a conversation at a time, once that's confirmed", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter, keys.down)
                app.type("d")
                expect(app.lines(2, 5)):same { "Messages", "", "Delete the 2 messages with", "0007?" }
                expect(app.line(20)):eq(" Delete   Keep")
                app.key(keys.right, keys.enter)
                expect(phone.deleted):same {}
                app.type("d")
                app.key(keys.enter)
                expect(phone.deleted):same { 1, 2 }
                expect(app.line(4)):str_match("^%*0100 ")
                expect(app.line(5)):eq("")
            end)
        end)

        it("are used with the mouse", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.event("mouse_click", 1, 5, 4)
                expect(app.line(2)):eq("Messages             1 new")
                app.event("mouse_click", 1, 5, 5)
                expect(app.line(2)):eq("0007                  Back")
                -- A click on a message chooses it, and one on the line to write in goes back to writing.
                app.event("mouse_click", 1, 3, 3)
                expect(app.line(19)):eq("D: delete  R: resend")
                expect(app.bg(3)):eq(("0"):rep(26))
                app.event("mouse_click", 1, 3, 20)
                expect(app.line(19)):eq("Enter: send  Tab: choose")
                app.event("mouse_click", 1, 24, 2)
                expect(app.line(2)):eq("Messages             1 new")
            end)
        end)
    end)

    describe("new message", function()
        it("asks for a number, then opens its conversation", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                app.key(keys.down, keys.enter)
                expect(app.lines(2, 4)):same { "New message", "", "To:" }
                expect(app.line(20)):eq("Enter: OK  Backspace: back")

                -- Not without a number.
                app.key(keys.enter)
                expect(app.line(6)):eq("Enter a number first.")
                app.type(" 0007 ")
                app.key(keys.enter)
                expect(app.lines(2, 3)):same { "0007                  Back", "No messages yet." }
                app.type("Hi")
                app.key(keys.enter)
                expect(phone.sent):same { { "0007", "Hi" } }

                -- And back to where it was asked for.
                app.key(keys.backspace)
                expect(app.line(2)):eq("Phone             No. 0042")
            end)
        end)

        it("is asked for with N in the list, and may be a number there's a conversation with", function()
            local phone = fake_phone()
            phone.messages = message_fixture()
            run(phone, {}, function(app)
                app.key(keys.enter)
                app.type("n")
                expect(app.line(2)):eq("New message")
                app.type("0100")
                app.key(keys.enter)
                expect(app.line(3)):eq("Meet at the station at")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Messages")
            end)
        end)

        it("is a number edited like any text, and left with Backspace once it's empty", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                app.key(keys.down, keys.enter)
                app.type("12")
                app.key(keys.left)
                app.type("0")
                app.key(keys.home, keys.delete, keys["end"])
                app.type("3")
                expect(app.line(4)):eq("To: 023")
                -- A number is short.
                app.type(("9"):rep(30))
                expect(app.line(4)):eq("To: 023" .. ("9"):rep(17))

                for _ = 1, 20 do app.key(keys.backspace) end
                expect(app.line(4)):eq("To:")
                expect(app.line(2)):eq("New message")
                -- Holding it doesn't leave.
                app.event("key", keys.backspace, true)
                expect(app.line(2)):eq("New message")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(phone.sent):same {}
            end)
        end)
    end)

    describe("networks", function()
        it("are listed, with the one in use", function()
            local phone = fake_phone()
            phone.networks = network_fixture()
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.enter)
                expect(app.lines(2, 8)):same {
                    "Networks",
                    "",
                    " *Automatic",
                    "> ACME  home          ||||",
                    "  BETA  partner       ||..",
                    "  GAMMA unknown          -",
                    "",
                }
                expect(app.lines(19, 20)):same { "> in use  * chosen", "Q/Backspace: back" }
            end)

            run(phone, { width = 51, height = 19 }, function(app)
                app.key(keys.down, keys.down, keys.enter)
                expect(app.line(5)):eq("> ACME  home" .. (" "):rep(35) .. "||||")
                expect(app.line(7)):eq("  GAMMA unknown" .. (" "):rep(35) .. "-")
                expect(app.line(19)):eq("> in use  * chosen  Q/Backspace: back")
            end)
        end)

        it("are kept up to date", function()
            local phone = fake_phone()
            phone.networks = network_fixture()
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.enter, keys.down, keys.down)
                expect(app.bg(6)):eq(("0"):rep(26))

                -- A new network comes into range, before the one which is chosen.
                phone.networks[2].signal = nil
                table.insert(phone.networks, 2, { name = "DELTA", kind = "partner", allowed = true, signal = -72, serving = false, selected = false })
                app.timers(2)
                expect(app.lines(5, 8)):same {
                    "> ACME  home          ||||",
                    "  DELTA partner       |||.",
                    "  BETA  partner          -",
                    "  GAMMA unknown          -",
                }
                expect(app.bg(7)):eq(("0"):rep(26))

                -- And again, later.
                phone.networks[3].signal = -99
                app.timers(2)
                expect(app.line(7)):eq("  BETA  partner       |...")
            end)
        end)

        it("are chosen", function()
            local phone = fake_phone()
            phone.networks = network_fixture()
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.enter, keys.down, keys.down, keys.enter)
                expect(phone.chosen):same { "BETA" }
                expect(app.lines(4, 6)):same {
                    "  Automatic",
                    "> ACME  home          ||||",
                    " *BETA  partner       ||..",
                }
                expect(app.line(18)):eq("Using BETA only.")

                -- Automatic lets the phone choose again.
                app.event("mouse_click", 1, 4, 4)
                expect(phone.chosen):same { "BETA", "auto" }
                expect(app.lines(4, 6)):same {
                    " *Automatic",
                    "> ACME  home          ||||",
                    "  BETA  partner       ||..",
                }
                expect(app.lines(17, 18)):same { "The phone chooses the", "network." }
            end)
        end)

        it("cut a long name short", function()
            local phone = fake_phone()
            phone.networks = network_fixture()
            phone.networks[3].name = "GAMMA-TELECOM"
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.enter)
                expect(app.lines(5, 7)):same {
                    "> ACME        home    ||||",
                    "  BETA        partner ||..",
                    "  GAMMA-TELEC unknown    -",
                }
            end)
        end)

        it("may be one the phone knows of no agreement with, which it tries", function()
            local phone = fake_phone()
            phone.networks = network_fixture()
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.enter, keys.up, keys.enter)
                expect(phone.chosen):same { "GAMMA" }
                expect(app.line(18)):eq("Using GAMMA only.")
                expect(app.line(4)):eq("  Automatic")
                expect(app.line(7)):eq(" *GAMMA unknown          -")
            end)
        end)

        it("say why one can't be chosen", function()
            local phone = fake_phone()
            phone.networks, phone.refuse_network = network_fixture(), "No such network"
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.enter, keys.up, keys.enter)
                expect(phone.chosen):same { "GAMMA" }
                expect(app.line(18)):eq("No such network")
                expect(app.line(4)):eq(" *Automatic")
                expect(app.line(7)):eq("  GAMMA unknown          -")
            end)
        end)
    end)

    describe("cell service", function()
        it("is turned off and on", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                app.key(keys.down, keys.down, keys.down)
                expect(app.line(7)):eq(" Cell service: On")
                app.key(keys.enter)
                expect(phone.enabled):same { false }

                -- The bar goes, and the menu says how to get it back.
                expect(app.lines(1, 7)):same {
                    "Phone             No. 0042",
                    "",
                    " Messages",
                    " New message",
                    " Networks",
                    " Cell service: Off",
                    " Advanced settings",
                }
                expect(app.bg(6)):eq(("0"):rep(26))
                expect(app.lines(17, 20)):same {
                    "Cell service is off.",
                    "Choose Cell service to",
                    "turn it on.",
                    "Enter: choose  Q: quit",
                }

                app.key(keys.enter)
                expect(phone.enabled):same { false, true }
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.line(7)):eq(" Cell service: On")
                expect(app.bg(7)):eq(("0"):rep(26))
                expect(app.line(19)):eq("")
            end)
        end)

        it("says why it can't be turned on", function()
            local phone = fake_phone()
            phone.info.state, phone.info.enabled, phone.no_modem = "off", false, true
            run(phone, {}, function(app)
                app.event("mouse_click", 1, 2, 6)
                expect(phone.enabled):same { true }
                expect(app.line(6)):eq(" Cell service: Off")
                expect(app.lines(18, 19)):same { "This needs a wireless", "modem" }
                -- The next thing chosen clears it.
                app.key(keys.up, keys.enter, keys.backspace)
                expect(app.line(17)):eq("Cell service is off.")
            end)
        end)
    end)

    describe("advanced settings", function()
        local function open(app)
            app.key(keys.down, keys.down, keys.down, keys.down, keys.enter)
            expect(app.line(2)):eq("Advanced settings")
        end

        it("say which bands the phone may use, and turn each off and on", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                open(app)
                expect(app.line(4)):str_match("^ Bands +any$")
                expect(app.line(5)):str_match("^ Pinned cell +none$")
                app.key(keys.enter)
                expect(app.lines(2, 4)):same { "Bands", "", " * Any band" }
                for i, band in ipairs { "b31 +450MHz", "b28 +700MHz", "b20 +800MHz", "b8 +900MHz", "b3 +1800MHz", "b1 +2100MHz", "b7 +2600MHz" } do
                    expect(app.line(4 + i)):str_match("^ %* " .. band .. "$")
                end
                -- Turning one off leaves the others.
                app.key(keys.down, keys.enter)
                expect(phone.bands):same { { "b28", "b20", "b8", "b3", "b1", "b7" } }
                expect(app.line(4)):eq("   Any band")
                expect(app.line(5)):str_match("^   b31 +450MHz$")
                expect(app.line(6)):str_match("^ %* b28 +700MHz$")
                expect(app.says("Using only b28, b20, b8, b3, b1, b7.")):eq(true)
                -- And on again is any band, as is saying so.
                app.key(keys.enter)
                expect(phone.bands[2]):same { "b31", "b28", "b20", "b8", "b3", "b1", "b7" }
                expect(app.line(4)):eq(" * Any band")
                app.key(keys["end"], keys.enter)
                app.key(keys.home, keys.enter)
                expect(phone.bands[4]):eq("any")
                expect(app.says("Using any band.")):eq(true)

                -- The last band can't be turned off, and what the phone won't do is said.
                phone.info.bands = { "b3" }
                app.event("cell_state", "attached")
                app.key(keys.home, keys.down, keys.down, keys.down, keys.down, keys.down, keys.enter)
                expect(#phone.bands):eq(4)
                expect(app.says("The phone needs a band to use.")):eq(true)
                phone.refuse = "Not now"
                app.key(keys.down, keys.enter)
                expect(phone.bands[5]):same { "b3", "b1" }
                expect(app.says("Not now")):eq(true)

                app.key(keys.backspace)
                expect(app.line(4)):str_match("^ Bands +b3$")
            end)
        end)

        it("set how much power the phone sends with, and say what it may send with", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                open(app)
                expect(app.line(6)):str_match("^ Transmit power +23 dBm$")
                app.key(keys.down, keys.down, keys.enter)
                expect(app.lines(2, 4)):same { "Transmit power", "", "dBm:" }
                expect(app.says("This pocket computer sends with -30 to 23 dBm.")):eq(true)
                expect(app.says("Empty: 23 dBm. A cell hears the phone only as far as its power reaches.")):eq(true)

                -- What isn't a number, or what the phone won't take, is said, and changes nothing.
                app.type("lots")
                app.key(keys.enter)
                expect(app.says("Enter a number of dBm, or nothing for the default.")):eq(true)
                expect(phone.powers):same {}
                for _ = 1, 4 do app.key(keys.backspace) end
                phone.refuse = "This pocket computer sends with -30 to 23 dBm"
                app.type("30")
                app.key(keys.enter)
                expect(phone.powers):same { 30 }
                expect(app.line(2)):eq("Transmit power")
                expect(app.says("This pocket computer sends with -30 to 23 dBm")):eq(true)

                phone.refuse = nil
                app.key(keys.backspace, keys.backspace)
                app.type("12.5")
                app.key(keys.enter)
                expect(phone.powers[2]):eq(12.5)
                expect(app.line(2)):eq("Advanced settings")
                expect(app.line(6)):str_match("^ Transmit power +12.5 dBm$")
                expect(app.says("Sending with 12.5 dBm.")):eq(true)

                -- It begins with what it was set to; emptied, the phone sends with its default.
                app.key(keys.enter)
                expect(app.line(4)):eq("dBm: 12.5")
                for _ = 1, 4 do app.key(keys.backspace) end
                app.key(keys.enter)
                expect(phone.powers[3]):eq("default")
                expect(app.says("Sending with 23 dBm, the default.")):eq(true)
                expect(app.line(6)):str_match("^ Transmit power +23 dBm$")

                -- On a computer which runs a cell, the cell's power is the one it sends with; an ender modem is weaker.
                phone.power.cell, phone.power.kind, phone.power.device, phone.power.most = 30, "ender", "computer", 50
                app.timers(2)
                expect(app.line(6)):str_match("^ Transmit power +30 dBm$")
                app.key(keys.enter)
                expect(app.says("This computer sends with -30 to 50 dBm.")):eq(true)
                expect(app.says("An ender modem radiates less than it's set to.")):eq(true)
                expect(app.says("While this computer runs a cell, it sends with the cell's 30 dBm.")):eq(true)
                app.key(keys.tab)
                expect(app.line(2)):eq("Advanced settings")
            end)
        end)

        it("turn using two cells at once off and on", function()
            local phone = fake_phone()
            phone.info.two_links = true
            run(phone, {}, function(app)
                open(app)
                expect(app.line(7)):str_match("^ Two links +On$")
                app.key(keys.down, keys.down, keys.down, keys.enter)
                expect(phone.two_links):same { false }
                expect(app.line(2)):eq("Advanced settings")
                expect(app.line(7)):str_match("^ Two links +Off$")
                expect(app.says("The phone uses one cell at a time.")):eq(true)
                app.key(keys.enter)
                expect(phone.two_links):same { false, true }
                expect(app.line(7)):str_match("^ Two links +On$")
                expect(app.says("On the move, the phone uses two cells at once.")):eq(true)

                phone.refuse = "Not now"
                app.key(keys.enter)
                expect(app.line(7)):str_match("^ Two links +On$")
                expect(app.says("Not now")):eq(true)
            end)
        end)

        it("set the time zone automatically, or from a list of the world's once that's turned off", function()
            local phone = fake_phone()
            phone.info.auto_time_zone, phone.info.network_time_zone, phone.time_zone = true, 1, 1
            run(phone, {}, function(app)
                open(app)
                expect(app.line(8)):str_match("^ Time zone +UTC%+01:00$")
                app.key(keys.down, keys.down, keys.down, keys.down, keys.enter)
                expect(app.line(2)):eq("Time zone")
                -- A pocket computer has room for a shorter name.
                expect(app.line(4)):str_match("^ Set automatically +On$")
                expect(app.line(5)):str_match("^ Time zone +UTC%+01:00$")
                expect(app.fg(5):sub(2, 10)):eq(("8"):rep(9))
                expect(app.says("From your network, which says UTC+01:00.")):eq(true)

                -- While it's set automatically, the time zone can't be chosen.
                app.key(keys.down, keys.enter)
                expect(app.line(2)):eq("Time zone")
                expect(app.says("Turn off Set automatically to choose one.")):eq(true)
                expect(phone.time_zones):same {}

                -- Turned off, it can: from a list, which begins at the one it has.
                app.key(keys.up, keys.enter)
                expect(phone.auto_time_zones):same { false }
                expect(app.line(4)):str_match("^ Set automatically +Off$")
                expect(app.fg(5):sub(2, 10)):eq(("0"):rep(9))
                expect(app.says("Chosen by hand.")):eq(true)
                app.key(keys.down, keys.enter)
                expect(app.line(2)):eq("Choose a time zone   16/38")
                expect(app.line(19)):eq(" * UTC+01:00 Berlin")
                expect(app.bg(19):sub(1, 5)):eq(("0"):rep(5))
                expect(app.line(4)):eq("   UTC-12:00 Baker Island")
                app.key(keys.down, keys.down, keys.down, keys.enter)
                expect(phone.time_zones):same { 3.5 }
                expect(app.line(2)):eq("Time zone")
                expect(app.line(5)):str_match("^ Time zone +UTC%+03:30$")
                expect(app.says("The time zone is UTC+03:30.")):eq(true)

                -- One which isn't in the list is listed first, as it is: and Q leaves the list as it was.
                phone.time_zone = 0.9
                app.key(keys.enter)
                expect(app.line(4)):eq(" * UTC+00:54")
                expect(app.line(5)):eq("   UTC-12:00 Baker Island")
                app.key(keys.backspace)
                expect(phone.time_zones):same { 3.5 }

                -- On again, back where it was.
                app.key(keys.up, keys.enter)
                expect(phone.auto_time_zones):same { false, true }
                expect(app.line(4)):str_match("^ Set automatically +On$")
                app.key(keys.backspace)
                expect(app.line(2)):eq("Advanced settings")
            end)
        end)

        it("say the whole name of the time zone setting, where there's room", function()
            local phone = fake_phone()
            phone.info.auto_time_zone = true
            run(phone, { width = 39 }, function(app)
                open(app)
                app.key(keys.down, keys.down, keys.down, keys.down, keys.enter)
                expect(app.line(4)):str_match("^ Set time zone automatically +On$")
                -- With no time zone from the network, it says the phone keeps its own.
                expect(app.says("Your network doesn't say its time zone here: the phone keeps the one it has.")):eq(true)
            end)
        end)

        it("pin the phone to a cell it hears, and let it choose again", function()
            local phone = fake_phone()
            phone.info.heard = {
                { id = 12, network = "ACME", signal = -71.6, fresh = true, band = "b20", serving = true },
                { id = 12, network = "BETA", signal = -71.6, fresh = true, band = "b20" },
                { id = 18075 * 2 ^ 31 + 12, network = "ACME", signal = -80, fresh = true, band = "b3" },
                { id = 11, network = "ACME", signal = -95.2, fresh = false },
            }
            run(phone, {}, function(app)
                open(app)
                app.key(keys.down, keys.enter)
                expect(app.lines(2, 4)):same { "Pinned cell", "", " * The phone chooses" }
                expect(app.line(5)):str_match("^   #12 ACME +b20 %-72$")
                expect(app.line(6)):str_match("^   #12 b3/1 ACME +b3 %-80$")
                expect(app.line(7)):str_match("^   #11 ACME +%- %-95$")
                app.key(keys.down, keys.down, keys.enter)
                expect(phone.pins):same { 18075 * 2 ^ 31 + 12 }
                expect(app.line(4)):eq("   The phone chooses")
                expect(app.line(6)):str_match("^ %* #12 b3/1 ACME +b3 %-80$")
                expect(app.says("Pinned to cell #12 b3/1.")):eq(true)
                app.key(keys.backspace)
                expect(app.line(5)):str_match("^ Pinned cell +#12 b3/1$")

                -- A cell it's pinned to but can't hear is still there, to see and to let go of.
                phone.info.pinned, phone.info.heard = 99, {}
                app.key(keys.enter)
                expect(app.line(4)):eq("   The phone chooses")
                expect(app.line(5)):str_match("^ %* #99 +not heard$")
                app.key(keys.home, keys.enter)
                expect(phone.pins[2]):eq("none")
                expect(app.says("The phone chooses its cell.")):eq(true)
                expect(app.line(5)):eq("")
            end)
        end)
    end)

    describe("monitor", function()
        it("is shown beneath the bar, until Q is pressed", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                app.key(keys.up, keys.up)
                expect(app.bg(9)):eq(("0"):rep(26))
                app.key(keys.enter)
                app.event("cell_state", "attached")
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.line(2)):str_match("^ Cell monitor    %d%d:%d%d:%d%d$")
                expect(app.lines(3, 4)):same { "Attached", "Net  ACME" }
                expect(app.line(20)):eq("Press Q to quit")

                app.type("q")
                expect(app.finished()):eq(false)
                expect(app.line(2)):eq("Phone             No. 0042")
                expect(app.line(9)):eq(" Monitor")
                expect(app.bg(9)):eq(("0"):rep(26))
            end)
        end)

        it("stops the menus too when it's terminated", function()
            local phone = fake_phone()
            run(phone, {}, function(app)
                app.key(keys.up, keys.up, keys.enter)
                app.event("cell_state", "attached")
                expect(app.line(2)):str_match("^ Cell monitor")
                app.event("terminate")
                expect(app.finished()):eq(true)
            end)
        end)

        it("says why it can't listen", function()
            local phone = fake_phone({ state = "none", enabled = false, selection = "auto", roaming = false })
            stub(net.cell, "listen", function() return nil, "This needs a wireless modem" end)
            run(phone, {}, function(app)
                app.key(keys.down)
                app.key(keys.enter)
                expect(app.lines(1, 5)):same { "Phone", "", " Cell service: Off", " Monitor", " Quit" }
                expect(app.lines(18, 19)):same { "This needs a wireless", "modem" }
            end)
        end)
    end)

    describe("bar", function()
        local function program(text)
            local file = fs.open("/test-files/under_bar.lua", "w")
            file.write(text)
            file.close()
        end

        it("runs a program beneath the bar", function()
            program([[
                local w, h = term.getSize()
                print(("Size %dx%d"):format(w, h))
                local _, button, x, y = os.pullEvent("mouse_click")
                print(("Click %d at %d,%d"):format(button, x, y))
                os.pullEvent("term_resize")
                print(("Size %dx%d"):format(term.getSize()))
                os.pullEvent("key")
                print(table.concat({ ... }, " "))
            ]])
            local phone = fake_phone()
            run(phone, { args = { "bar", "/test-files/under_bar.lua", "one", "two" } }, function(app)
                expect(app.lines(1, 3)):same { " ACME           \25\24 [|||.]", "Size 26x19", "" }

                -- It only gets what it waits for, and no clicks on the bar.
                app.event("key", keys.a, false)
                app.event("mouse_click", 1, 3, 1)
                expect(app.line(3)):eq("")
                app.event("mouse_click", 2, 3, 5)
                expect(app.line(3)):eq("Click 2 at 3,4")

                -- Without the bar, it has the whole screen.
                phone.info.state = "off"
                app.event("cell_state", "off")
                expect(app.lines(1, 4)):same { "Size 26x19", "Click 2 at 3,4", "Size 26x20", "" }
                phone.info.state = "attached"
                app.event("cell_state", "attached")
                expect(app.lines(1, 4)):same { " ACME           \25\24 [|||.]", "Size 26x19", "Click 2 at 3,4", "Size 26x20" }
                -- The cursor is the program's, not the bar's.
                expect({ app.screen.getCursorPos() }):same { 1, 5 }

                -- When it ends, so does the bar, and what it wrote is still there.
                expect(app.finished()):eq(false)
                app.event("key", keys.a, false)
                expect(app.finished()):eq(true)
                expect(app.lines(1, 5)):same { "Size 26x19", "Click 2 at 3,4", "Size 26x20", "one two", "" }
                expect({ term.getCursorPos() }):same { 1, 5 }
                expect(term.current()):eq(app.screen)
            end)
        end)

        it("runs a shell if no program is given", function()
            run(fake_phone(), { args = { "bar" } }, function(app)
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.lines(2, 3)):same { os.version(), ">" }
                app.type("exit")
                app.key(keys.enter)
                expect(app.finished()):eq(true)
                expect(app.lines(1, 2)):same { os.version(), "> exit" }
            end)
        end)

        it("is turned off and on, for when the computer starts too", function()
            stub(settings, "save", function() return true end)
            local ok, err = pcall(run, fake_phone(), { args = { "bar" } }, function(app)
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                app.type("cell bar off")
                app.key(keys.enter)
                expect(settings.get("cell.bar")):eq(false)
                -- The bar goes at once (the command says so with an event), and the shell has the whole screen.
                app.event("cell_state", "attached")
                expect(app.lines(1, 3)):same { os.version(), "> cell bar off", "The status bar is off." }

                app.type("cell bar on")
                app.key(keys.enter)
                expect(settings.get("cell.bar")):eq(true)
                app.event("cell_state", "attached")
                expect(app.line(1)):eq(" ACME           \25\24 [|||.]")
                expect(app.find("The status bar is on.")):ne(nil)
            end)
            settings.unset("cell.bar")
            if not ok then error(err, 0) end
        end)

        it("starts with the computer once it has a SIM (or listens for cells), unless it's turned off", function()
            local bar = require "cc.internal.net.cell.bar"
            local phone = fake_phone()
            expect(bar.at_startup()):eq(true)
            phone.info.network, phone.info.enabled = nil, false
            expect(bar.at_startup()):eq(false)
            -- Without a SIM, once told to listen for cells.
            phone.info.enabled = true
            expect(bar.at_startup()):eq(true)

            phone.info.network = "ACME"
            settings.set("cell.bar", false)
            local off = bar.at_startup()
            settings.unset("cell.bar")
            expect(off):eq(false)
        end)

        it("is completed, with the program to run", function()
            expect(shell.complete("cell g")):same { "ui" }
            expect(shell.complete("cell b")):same { "ands ", "ar " }
            expect(shell.complete("cell bar of")[1]):eq("f")
            expect(shell.complete("cell bar cellc")):same { "ore " }
            expect(shell.complete("cell bar cell m")):same { "essages", "onitor" }
            expect(shell.complete("cell gui ")):eq(nil)
        end)

        it("has one bar, whatever runs beneath it", function()
            run(fake_phone(), { args = { "bar", "/rom/programs/net/cell.lua", "gui" } }, function(app)
                expect(app.lines(1, 4)):same { " ACME           \25\24 [|||.]", "Phone             No. 0042", "", " Messages" }
                app.type("q")
                expect(app.finished()):eq(true)
            end)
        end)

        it("gives the screen back when the program fails", function()
            local bar = require "cc.internal.net.cell.bar"
            fake_phone()
            with_window(26, 20, function()
                local screen = term.current()
                term.setTextColour(colours.orange)
                term.setBackgroundColour(colours.green)

                expect.error(bar.run, function()
                    term.setTextColour(colours.red)
                    term.setCursorBlink(true)
                    print("Before")
                    error("Oh no", 0)
                end):eq("Oh no")

                expect(term.current()):eq(screen)
                expect({ term.getTextColour(), term.getBackgroundColour(), term.getCursorBlink() })
                    :same { colours.orange, colours.green, false }
                expect((screen.getLine(1):gsub(" +$", ""))):eq("Before")
            end)
        end)

        it("returns what the function does", function()
            local bar = require "cc.internal.net.cell.bar"
            fake_phone()
            with_window(26, 20, function()
                local function add(a, b)
                    local w, h = term.getSize()
                    return a + b, w, h
                end
                expect({ bar.run(add, 1, 2) }):same { 3, 26, 19 }
            end)
        end)

        it("leaves a program its own terminal", function()
            program([[
                local outer = term.current()
                local inner = window.create(outer, 1, 3, 12, 2)
                term.redirect(inner)
                write("Inner")
                os.pullEvent("key")
                write(" still")
                term.redirect(outer)
            ]])
            run(fake_phone(), { args = { "bar", "/test-files/under_bar.lua" } }, function(app)
                expect(app.lines(1, 5)):same { " ACME           \25\24 [|||.]", "", "", "Inner", "" }
                app.event("cell_state", "attached")
                app.event("key", keys.a, false)
                expect(app.lines(1, 4)):same { "", "", "Inner still", "" }
            end)
        end)
    end)
end)
