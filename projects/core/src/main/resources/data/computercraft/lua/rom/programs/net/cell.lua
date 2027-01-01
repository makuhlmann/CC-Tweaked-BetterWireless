-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

local args = { ... }

local function usage()
    local name = arg[0] or fs.getName(shell.getRunningProgram())
    print("Usages:")
    print(name)
    print(name .. " status")
    print(name .. " activate <network> <code>")
    print(name .. " send <number> <message>")
    print(name .. " messages")
    print(name .. " networks")
    print(name .. " network <name>|auto")
    print(name .. " bands [all|<band>...]")
    print(name .. " pin [<cell> [carrier]|off]")
    print(name .. " power [<dBm>|default]")
    print(name .. " twolinks [on|off]")
    print(name .. " timezone [auto|<offset>]")
    print(name .. " on|off")
    print(name .. " monitor")
    print(name .. " locate")
    print(name .. " gui")
    print(name .. " bar [program] [arguments]")
    print(name .. " bar on|off")
end

if not crypto or not enclave then
    printError("Phones need the crypto and enclave APIs, which are turned off on this server")
    return
end

-- A cell's ID, for people to read: its computer's, and its carrier if it's one of a computer's further cells (a cell
-- site with several bands has a cell on each). And just its computer's, where there's little room.
local function cell_label(id)
    if type(id) ~= "number" then return tostring(id) end
    return require("cc.internal.net.cell.common").cell_label(id)
end
local function site_label(id)
    if type(id) ~= "number" then return tostring(id) end
    return ("%d"):format((require("cc.internal.net.cell.common").site_of(id)))
end

local STATES = {
    none = "No SIM: activate one with 'cell activate', or listen for cells with 'cell on'",
    off = "Cell service is turned off",
    inactive = "No SIM: listening for cells",
    activating = "Activating",
    searching = "Searching for a cell",
    attaching = "Attaching",
    attached = "Attached",
    rejected = "Rejected",
}

-- Everything about the phone's service on one screen, which fits a pocket computer: its state, the cells it hears (of
-- any network), the carriers it hears them on, and what has happened lately. It's redrawn every second, and whenever
-- the state changes. Q or Backspace leaves it, as in the menus. This returns false if it was terminated.
local function monitor()
    local ok, err = net.cell.listen()
    if not ok then
        printError(err)
        return true
    end

    local parent = term.current()
    local colour = parent.isColour()
    -- Basic computers show greys, but no other colours.
    local function c(wanted, grey)
        if colour then return wanted end
        return grey or colours.white
    end

    local SHORT_STATES = {
        none = "No SIM", off = "Turned off", inactive = "No SIM", activating = "Activating", searching = "Searching",
        attaching = "Attaching", attached = "Attached", rejected = "Rejected",
    }
    local STATE_COLOURS = {
        attached = c(colours.lime), searching = c(colours.yellow), attaching = c(colours.yellow),
        activating = c(colours.yellow), rejected = c(colours.red), inactive = colours.lightGrey, none = colours.lightGrey,
    }
    local HEADER_BG = c(colours.blue, colours.grey)

    local function fit(text, width)
        text = tostring(text)
        if #text > width then return text:sub(1, width) end
        return text .. (" "):rep(width - #text)
    end
    local function round(x) return math.floor(x + 0.5) end

    -- How many of four bars a signal gets, as the status bar shows it.
    local bars = require "cc.internal.net.cell.bar".signal_bars
    local bands = require "cc.internal.net.bands"

    -- The carrier a cell is on, by name (b20/1), or its band if that's all there is to go by.
    local function carrier_label(cell)
        return cell.carrier and bands.carrier_name(cell.carrier) or cell.band or "-"
    end

    --[[ The carriers cells were heard on, lowest first: how many cells are on each, the networks they're of, and the best
    of them (the strongest heard lately, or of all, if none was). ]]
    local function carriers_of(heard)
        local list, by_carrier = {}, {}
        for _, cell in ipairs(heard) do
            local carrier = cell.carrier
            if carrier then
                local entry = by_carrier[carrier]
                if not entry then
                    entry = { carrier = carrier, ids = {}, count = 0, networks = {}, network_count = 0 }
                    by_carrier[carrier] = entry
                    list[#list + 1] = entry
                end
                if not entry.ids[cell.id] then entry.ids[cell.id], entry.count = true, entry.count + 1 end
                if not entry.networks[cell.network] then
                    entry.networks[cell.network], entry.network_count = true, entry.network_count + 1
                end
                local best = entry.best
                local fresh, best_fresh = cell.fresh == true, best ~= nil and best.fresh == true
                if not best or (fresh and not best_fresh) or (fresh == best_fresh and cell.signal > best.signal) then
                    entry.best = cell
                end
                if cell.serving then entry.serving = true end
            end
        end
        table.sort(list, function(a, b) return a.carrier < b.carrier end)
        return list
    end

    local function describe(event)
        local kind = event.kind
        if kind == "attached" and event.roaming then
            return ("Roaming #%s %s"):format(cell_label(event.cell), event.roaming), c(colours.lime)
        elseif kind == "attached" then return ("Attached #%s"):format(cell_label(event.cell)), c(colours.lime)
        elseif kind == "home" then return ("Home from #%s"):format(cell_label(event.from)), c(colours.lightBlue)
        elseif kind == "service" then return ("Full service from #%s"):format(cell_label(event.from)), c(colours.lightBlue)
        elseif kind == "handover" then
            return ("Moved #%s > #%s"):format(cell_label(event.from), cell_label(event.to)), c(colours.lightBlue)
        elseif kind == "lost" then return ("Lost #%s"):format(cell_label(event.cell)), c(colours.orange)
        elseif kind == "rejected" then return "Rejected: " .. tostring(event.reason), c(colours.red)
        elseif kind == "activated" then return "Activated on " .. tostring(event.network), c(colours.lime)
        elseif kind == "activation_failed" then return "Not activated: " .. tostring(event.reason), c(colours.red)
        end
        return tostring(kind), colours.white
    end

    local win
    local function resize()
        local w, h = parent.getSize()
        win = window.create(parent, 1, 1, w, h, false)
    end
    resize()

    local function draw()
        local info = net.cell.info()
        local heard, events = info.heard or {}, info.events or {}
        local w, h = win.getSize()
        win.setVisible(false)
        win.setBackgroundColour(colours.black)
        win.clear()

        local y = 0
        local function line(text, fg, bg)
            y = y + 1
            if y > h then return end
            win.setCursorPos(1, y)
            win.setBackgroundColour(bg or colours.black)
            win.setTextColour(fg or colours.white)
            win.write(fit(text, w))
        end
        -- Write over part of the current line.
        local function at(x, text, fg, bg)
            if y > h or x < 1 then return end
            win.setCursorPos(x, y)
            win.setBackgroundColour(bg or colours.black)
            win.setTextColour(fg or colours.white)
            win.write(text)
        end
        local function right(text, fg, bg)
            if #text < w then at(w - #text + 1, text, fg, bg) end
        end

        local serving
        for _, cell in ipairs(heard) do
            if cell.serving then serving = cell end
        end
        -- Without a SIM, the strongest cell around stands in for the one in use.
        local shown = serving
        if not info.network and type(info.strongest) == "table" then shown = info.strongest end

        line(" Cell monitor", colours.white, HEADER_BG)
        right(os.date("%H:%M:%S "), colours.white, HEADER_BG)

        local state = SHORT_STATES[info.state] or tostring(info.state)
        if info.state == "attached" and info.roaming then state = "Roaming" end
        line(state, STATE_COLOURS[info.state])
        if shown then
            -- Four bars, then a space.
            local count, x = bars(shown.signal, info.sensitivity), w - 4
            -- Our cell has gone quiet for now (behind a hill, say).
            if info.fading and shown == serving then count = 0 end
            at(x, ("|"):rep(count), STATE_COLOURS.attached)
            at(x + count, ("."):rep(4 - count), colours.grey)
        end
        local function row(label, value) line(("%-5s%s"):format(label, value)) end
        local network = info.network or "-"
        if info.state == "attached" and info.roaming then network = ("%s (on %s)"):format(network, tostring(info.serving_network)) end
        row("Net", network)
        row("No.", info.subscriber and ("%s (%s)"):format(info.subscriber.number, info.subscriber.id) or "-")
        row("IP", info.address or "-")
        if serving then
            row("Cell", ("#%s, %s, %d dBm"):format(cell_label(serving.id), carrier_label(serving), round(serving.signal)))
        elseif shown then
            -- (Its carrier is in its line below: the strongest cell is the first.)
            row("Cell", ("#%s %s, %d dBm"):format(cell_label(shown.id), tostring(shown.network), round(shown.signal)))
        else
            row("Cell", "-")
        end

        -- The carriers get up to a third of what's left. The cells and the events share the rest, giving either the
        -- other's spare lines.
        local carriers = carriers_of(heard)
        local left = h - y - 3
        local carrier_lines = math.max(1, math.min(#carriers, math.floor(left / 3)))
        left = left - carrier_lines
        local cell_lines = math.max(1, math.min(#heard, math.max(math.ceil(left / 2), left - #events)))
        local event_lines = left - cell_lines

        -- Cells' site names, if any cell says one, as wide as the longest: beside their IDs where there's still room for 8
        -- characters of the network (the mark, ID and spaces take 8 besides the name, the carrier and signal 11), or else
        -- in their place (on a pocket computer).
        local named = 0
        for _, cell in ipairs(heard) do
            if cell.name then named = math.max(named, #cell.name) end
        end
        local beside = named > 0 and w - 8 - named - 11 >= 8

        line(" Cells", colours.white, HEADER_BG)
        right(("%d "):format(#heard), colours.white, HEADER_BG)
        if #heard == 0 then line("None heard", colours.lightGrey) end
        for i = 1, math.min(#heard, cell_lines) do
            local cell = heard[i]
            if i == cell_lines and #heard > cell_lines then
                line(("  and %d more"):format(#heard - cell_lines + 1), colours.lightGrey)
                break
            end
            -- Our cell, the second we use as well, ours, fakes claiming to be ours, and other networks'.
            local own = info.network ~= nil and cell.network == info.network
            local mark, fg = " ", colours.lightGrey
            if cell.serving then
                mark, fg = ">", c(colours.lime)
            elseif cell.second then
                mark, fg = "+", c(colours.lime)
            elseif own and cell.verified == false then
                mark, fg = "!", c(colours.red)
            elseif own then
                fg = colours.white
            end
            if not cell.fresh then fg = colours.grey end
            -- Its carrier and signal on the right; after its network, [SMS] if it only carries messages (in place of the
            -- network where there's no room for both).
            -- (Its computer's ID: a cell site with several bands has a cell on each, and the carrier is alongside.)
            local id = "#" .. site_label(cell.id)
            if beside then
                id = fit(id, 5) .. " " .. fit(cell.name or "", named)
            else
                id = fit(cell.name or id, math.max(5, named))
            end
            local tail = (" %-5s %4d"):format(carrier_label(cell), round(cell.signal))
            local name_width = math.max(1, w - 2 - #id - #tail)
            local name = tostring(cell.network)
            if cell.service == "sms" then
                name = name_width > 6 and fit(name, name_width - 6):gsub(" +$", "") .. " [SMS]" or "[SMS]"
            end
            line(mark .. id .. " " .. fit(name, name_width) .. tail, fg)
        end

        -- Each carrier cells were heard on: whose it is, how many cells, and the strongest. ">" is the one in use.
        line(" Carriers", colours.white, HEADER_BG)
        right(("%d "):format(#carriers), colours.white, HEADER_BG)
        if #carriers == 0 then line("None heard", colours.lightGrey) end
        for i = 1, math.min(#carriers, carrier_lines) do
            local entry = carriers[i]
            if i == carrier_lines and #carriers > carrier_lines then
                line(("  and %d more"):format(#carriers - carrier_lines + 1), colours.lightGrey)
                break
            end
            local mark, fg = " ", colours.white
            if entry.serving then mark, fg = ">", c(colours.lime) end
            if not entry.best.fresh then fg = colours.grey end
            local cells = entry.count == 1 and "1 cell" or entry.count .. " cells"
            local tail = (" %s %4d"):format(cells, round(entry.best.signal))
            local whose_width = math.max(1, w - 7 - #tail)
            -- The strongest cell's network, and how many others share the carrier.
            local whose = tostring(entry.best.network)
            if entry.network_count > 1 then
                local more = ("+%d"):format(entry.network_count - 1)
                whose = fit(whose, math.max(1, whose_width - #more)):gsub(" +$", "") .. more
            end
            line(mark .. fit(bands.carrier_name(entry.carrier), 6) .. fit(whose, whose_width) .. tail, fg)
        end

        line(" Events", colours.white, HEADER_BG)
        if #events == 0 and event_lines > 0 then line("Nothing yet", colours.lightGrey) end
        for i = #events, math.max(1, #events - event_lines + 1), -1 do
            local text, fg = describe(events[i])
            line(os.date("%H:%M:%S ", math.floor(events[i].time / 1000)) .. text, fg)
        end

        if y < h then
            y = h - 1
            line("Press Q to quit", colours.grey)
        end
        win.setVisible(true)
    end

    term.setCursorBlink(false)
    local ran, failure = pcall(function()
        local timer = os.startTimer(0)
        -- Whether the last key was held down: then neither it nor the character it typed leaves, as in the menus.
        local held = false
        while true do
            local event, value, is_held = os.pullEvent()
            if event == "timer" and value == timer then
                draw()
                timer = os.startTimer(1)
            elseif event == "cell_state" then
                draw()
            elseif event == "key" then
                held = is_held
                if value == keys.backspace and not held then return end
            elseif event == "char" and (value == "q" or value == "Q") and not held then
                return
            elseif event == "term_resize" then
                resize()
                draw()
            end
        end
    end)
    term.setBackgroundColour(colours.black)
    term.setTextColour(colours.white)
    term.clear()
    term.setCursorPos(1, 1)
    if not ran and failure ~= "Terminated" then error(failure, 0) end
    -- Whether the user left it, rather than terminating it.
    return ran
end

local command = args[1]
if command == "monitor" and #args == 1 then
    monitor()
elseif command == nil or (command == "gui" and #args == 1) then
    -- The menus, which are what most people want: "cell status" says how the phone is doing in a few lines.
    require("cc.internal.net.cell.gui").run(monitor)
elseif command == "locate" and #args == 1 then
    -- Where this computer is, from the cells around which say where they are. One which isn't listening yet starts,
    -- and gives the cells a few seconds to be heard.
    if net.cell.info().state == "none" then
        local ok, err = net.cell.listen()
        if not ok then
            printError(err)
            return
        end
        print("Listening for cells...")
        sleep(5)
    end
    local x, y, z, off = net.cell.locate()
    if not x then
        printError(y)
    elseif off == 0 then
        print(("Position is %s,%s,%s"):format(x, y, z))
    elseif off == math.huge then
        print(("Position is %s,%s,%s, but it may be far off: the cells around say little about one direction"):format(x, y, z))
    else
        print(("Position is %s,%s,%s, within %s blocks"):format(x, y, z, off))
    end
elseif command == "bar" and #args == 2 and (args[2] == "on" or args[2] == "off") then
    -- Show the status bar or not, from when the computer starts too. A bar shown now comes or goes at once.
    local on = args[2] == "on"
    settings.set("cell.bar", on)
    settings.save()
    os.queueEvent("cell_state", net.cell.info().state)
    if not on then
        print("The status bar is off. 'cell bar on' turns it on again.")
    elseif term.current().cell_bar then
        print("The status bar is on.")
    else
        print("The status bar is on from when the computer starts. 'cell bar' shows it now.")
    end
elseif command == "bar" then
    -- Run a program beneath the status bar: a shell, if none is given.
    if #args == 1 then args[2] = "shell" end
    require("cc.internal.net.cell.bar").run(shell.execute, table.unpack(args, 2))
elseif command == "status" and #args == 1 then
    local info = net.cell.info()
    if info.state == "none" and info.network then
        -- It has a SIM, but the phone isn't running.
        print("Not running: this needs a wireless modem")
    else
        print(STATES[info.state] or info.state)
    end
    if info.state == "searching" and info.newer then
        print("The cells around run a newer version of the network than this phone. Update its software.")
    end
    if info.network then print("Network:  " .. info.network) end
    -- Without a SIM, the strongest cell around.
    local strongest = not info.network and info.strongest
    if strongest then
        print(("Strongest: #%s %s, %d dBm"):format(
            cell_label(strongest.id), tostring(strongest.network), math.floor(strongest.signal + 0.5)
        ))
    end
    if info.state == "attached" and info.roaming then print("Roaming:  on " .. tostring(info.serving_network)) end
    if info.messages_only then print("Messages only: this cell carries no packets") end
    if info.selection ~= "auto" then print("Only uses " .. tostring(info.selection)) end
    if info.bands then print("Only uses the bands " .. table.concat(info.bands, ", ")) end
    if info.pinned then print("Pinned to cell #" .. cell_label(info.pinned)) end
    if info.two_links == false then print("Only uses one cell at a time") end
    if info.subscriber then print(("Number:   %s (%s)"):format(tostring(info.subscriber.number), tostring(info.subscriber.id))) end
    if info.subscriber and info.subscriber.full then print(("          %s from other networks"):format(info.subscriber.full)) end
    if info.address then print("Address:  " .. info.address) end
    -- The DNS servers and domain our network gives us.
    local dns = info.subscriber and info.subscriber.dns
    if dns and info.state == "attached" then
        local parts = {}
        if dns.servers then parts[1] = table.concat(dns.servers, ", ") end
        if dns.domain then parts[#parts + 1] = "domain " .. dns.domain end
        print("DNS:      " .. table.concat(parts, ", "))
    end
    -- A router's own network, which its network routes to it.
    local routed = info.subscriber and info.subscriber.routed
    if routed then
        print(("Routes:   %s (%s)"):format(
            tostring(routed.network), routed.kind == "range" and "a range of the network's addresses" or "a network of its own"
        ))
    end
    if info.cell and info.state == "attached" then
        -- And a second, while it uses two at once.
        print("Cell:     #" .. cell_label(info.cell) .. (info.second and " and #" .. cell_label(info.second) or ""))
    end
    if info.rejected then printError(info.rejected) end
    if info.activation_error then printError(info.activation_error) end
    for _, cell in ipairs(info.cells or {}) do
        print(("  Cell #%-5s %4d dBm%s"):format(
            cell_label(cell.id), math.floor(cell.signal + 0.5),
            (cell.id == info.cell or cell.id == info.second) and " (in use)" or ""
        ))
    end
    if info.state == "inactive" and #(info.networks or {}) > 0 then
        print("Networks in range: " .. table.concat(info.networks, ", "))
    end
elseif command == "activate" and #args >= 3 then
    -- The code is the fewest words at the end which make one (20 characters, besides spaces and dashes), and the network
    -- everything before them, so a name with spaces needs no quotes. If none do, the network is the first word.
    local parse_code, split = require("cc.internal.net.cell.common").parse_code, 3
    for i = #args, 3, -1 do
        if parse_code(table.concat(args, " ", i)) then
            split = i
            break
        end
    end
    local network, code = table.concat(args, " ", 2, split - 1), table.concat(args, " ", split)
    -- Give the phone a moment to hear which networks are around.
    local info = net.cell.info()
    local deadline = os.clock() + 5
    while info.state ~= "inactive" and info.state ~= "rejected" and info.state ~= "none" and os.clock() < deadline do
        sleep(0.5)
        info = net.cell.info()
    end
    local ok, err
    for _ = 1, 6 do
        ok, err = net.cell.activate(network, code)
        if ok or err ~= "No cell of " .. network .. " in range" then break end
        sleep(1)
    end
    if not ok then
        printError(err)
        return
    end

    print("Activating...")
    -- The phone gives up by itself, once it has tried up to 8 cells: this is only in case it doesn't.
    local timer = os.startTimer(60)
    while true do
        local event, state = os.pullEvent()
        if event == "cell_state" and (state == "searching" or state == "attaching" or state == "attached") then
            info = net.cell.info()
            print(("Activated on %s, as number %s."):format(network, tostring(info.subscriber and info.subscriber.number)))
            break
        elseif (event == "cell_state" and state == "inactive") or (event == "timer" and state == timer) then
            printError(net.cell.info().activation_error or "Activation didn't finish")
            return
        end
    end
    -- Wait a little for the phone to attach.
    timer = os.startTimer(15)
    while net.cell.info().state ~= "attached" do
        local event, value = os.pullEvent()
        if event == "timer" and value == timer then break end
    end
    info = net.cell.info()
    if info.state == "attached" then print("Attached, with the address " .. info.address .. ".") end
elseif command == "send" and #args >= 3 then
    local ok, id = net.cell.send(args[2], table.concat(args, " ", 3))
    if not ok then
        printError(id)
        return
    end
    -- Without service, it waits until the phone has some.
    if net.cell.info().state ~= "attached" then
        print("No service. The message is sent once there is.")
        return
    end
    -- Wait for the network to say it has it.
    local timer = os.startTimer(20)
    while true do
        local event, a, b, c = os.pullEvent()
        if event == "cell_sent" and a == id then
            if b then print("Sent.") else printError(c or "Not sent") end
            break
        elseif event == "timer" and a == timer then
            print("Sending. The network hasn't answered yet.")
            break
        end
    end
elseif command == "messages" and #args == 1 then
    local messages = net.cell.messages()
    if #messages == 0 then print("No messages.") end
    for _, message in ipairs(messages) do
        local time = os.date("%Y-%m-%d %H:%M", message.time / 1000)
        if message.from then
            print(("%s  From %s: %s"):format(time, message.from, message.text))
        else
            local status = message.status == "sent" and "" or (" (%s)"):format(message.error or message.status)
            print(("%s  To %s: %s%s"):format(time, message.to, message.text, status))
        end
    end
    net.cell.markRead()
elseif command == "networks" and #args == 1 then
    -- A phone which was only just started hasn't heard much yet.
    net.cell.listen()
    local info, networks = net.cell.info(), net.cell.networks()
    print(info.selection == "auto" and "The phone chooses the network." or ("The phone only uses %s."):format(info.selection))
    if #networks == 0 then print("No networks in range.") end
    for _, network in ipairs(networks) do
        local kind = network.kind
        if not network.allowed then kind = "unknown" elseif kind == "other" then kind = "allowed" end
        local signal = network.signal and ("%4d dBm"):format(math.floor(network.signal + 0.5)) or "       -"
        print(("%s %-12s %-11s %s"):format(network.serving and ">" or " ", network.name, kind, signal))
    end
elseif command == "network" and #args >= 2 then
    -- A name with spaces may be in quotes, or not: everything after "network" is the name.
    local chosen = table.concat(args, " ", 2)
    local ok, err = net.cell.setNetwork(chosen)
    if not ok then
        printError(err)
    elseif chosen == "auto" then
        print("The phone chooses the network.")
    else
        print(("The phone only uses %s."):format(chosen))
        for _, network in ipairs(net.cell.networks()) do
            if network.name == chosen and not network.allowed then
                print(("It doesn't know whether %s carries its network's phones, so it tries."):format(chosen))
            end
        end
    end
elseif command == "bands" then
    -- Which bands the phone may use: shown, or set.
    if #args > 1 then
        local wanted
        if not (#args == 2 and (args[2] == "all" or args[2] == "any")) then
            wanted = {}
            for i = 2, #args do
                -- A band as a person might write it: "b3", "3", or its frequency, "1800" or "1800MHz".
                local word, found = args[i]:lower():gsub("mhz$", ""), nil
                for _, band in ipairs(require("cc.internal.net.bands").cellular()) do
                    if word == band.name or "b" .. word == band.name or word == band.label then found = band.name end
                end
                wanted[#wanted + 1] = found or args[i]
            end
        end
        local ok, err = net.cell.setBands(wanted)
        if not ok then
            printError(err)
            return
        end
    end
    local bands = net.cell.info().bands
    print(bands and ("The phone only uses the bands %s."):format(table.concat(bands, ", ")) or "The phone uses any band.")
elseif command == "pin" and #args <= 3 then
    -- Which cell the phone is pinned to: shown, or set.
    if #args > 1 then
        local cell
        if not (#args == 2 and (args[2] == "off" or args[2] == "none")) then
            -- A cell by its computer's ID: and by its carrier too, if it's one of the computer's further cells.
            local common = require("cc.internal.net.cell.common")
            cell = tonumber((args[2]:gsub("^#", "")))
            local carrier = args[3] and require("cc.internal.net.bands").parse_carrier(args[3])
            if not cell or (args[3] and not carrier) then
                printError("Expected a cell's ID, as 'cell status' lists them: 12, or 12 b3/1.")
                return
            end
            if carrier then cell = common.carrier_cell(cell, carrier) end
        end
        local ok, err = net.cell.pinCell(cell)
        if not ok then
            printError(err)
            return
        end
    end
    local pinned = net.cell.info().pinned
    if pinned then
        print(("The phone only uses cell #%s, and has no service where it can't hear it."):format(cell_label(pinned)))
    else
        print("The phone chooses its cell.")
    end
elseif command == "power" and #args <= 2 then
    -- How much power the phone sends with: shown, or set.
    if #args == 2 then
        local power
        if args[2] ~= "default" then
            power = tonumber((args[2]:gsub("dBm$", "")))
            if not power then
                printError("Expected a number of dBm, or 'default'.")
                return
            end
        end
        local ok, err = net.cell.setPower(power)
        if not ok then
            printError(err)
            return
        end
    end
    local power = net.cell.transmitPower()
    if power.cell then
        print(("The phone sends with this computer's cell's power, %g dBm."):format(power.cell))
    elseif power.power then
        print(("The phone sends with %g dBm."):format(power.power))
    else
        print(("The phone sends with %g dBm, the default."):format(power.default))
    end
    if power.least and power.most then
        print(("This %s may send with %g to %g dBm."):format(power.device, power.least, power.most))
    end
elseif command == "twolinks" and (#args == 1 or #args == 2 and (args[2] == "on" or args[2] == "off")) then
    -- Whether the phone may use two cells at once: shown, or set.
    if args[2] then net.cell.setTwoLinks(args[2] == "on") end
    if net.cell.info().two_links == false then
        print("The phone uses one cell at a time.")
    else
        print("On the move, the phone uses two cells at once.")
    end
elseif command == "timezone" and #args <= 2 then
    -- The computer's time zone: set automatically, from the network's, or by hand.
    local time_zones = require "cc.internal.time_zones"
    if args[2] == "auto" then
        net.cell.setAutoTimeZone(true)
    elseif args[2] then
        local hours = time_zones.parse(args[2])
        if not hours or hours < -12 or hours > 14 then
            printError("Expected a time zone from UTC-12:00 to UTC+14:00, such as UTC+1 or +5:30, or 'auto'.")
            return
        end
        net.cell.setAutoTimeZone(false)
        os.setTimeZone(hours)
    end
    local info, zone = net.cell.info(), time_zones.format(os.getTimeZone())
    if info.auto_time_zone == false then
        print(("The time zone is %s, chosen by hand. 'cell timezone auto' sets it from the network's."):format(zone))
    elseif info.network_time_zone then
        print(("The time zone is %s, from the network's."):format(zone))
    else
        print(("The time zone is %s. It's set from the network's, once the network says one."):format(zone))
    end
    print(("The time is %s."):format(textutils.formatTime(os.time(), true)))
elseif (command == "on" or command == "off") and #args == 1 then
    local ok, err = net.cell.setEnabled(command == "on")
    if not ok then
        printError(err)
    elseif command == "off" then
        print("Cell service is turned off.")
    elseif net.cell.info().network == nil then
        -- Without a SIM, the phone listens for cells, and shows the strongest.
        print("No SIM: listening for cells, from when the computer starts too.")
    else
        print("Cell service is turned on.")
    end
else
    usage()
end
