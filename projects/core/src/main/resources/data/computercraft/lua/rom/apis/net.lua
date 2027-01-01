-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[- A network stack: network addresses, names, datagrams, connections and ping, over any modem.

Every modem becomes a network *interface*. Each interface gets an address, such as `10.0.0.17/24`, and computers on
the same network can then reach each other by address or by name. The stack runs in the background on every computer,
much like [`rednet`].

By default, wired interfaces ask a DHCP server (the `dhcpd` program) for an address. If there isn't one, a computer
gives itself a link-local address in `169.254.0.0/16`, so computers on the same cable can talk with no setup at all.
Wireless and ender interfaces have no address until given one, so idle computers don't fill the airwaves with DHCP
requests: set them to `"dhcp"` or an address to use them. Fixed
addresses are set with the `ifconfig` program, or with [`net.setAddress`]. `ifconfig` saves them in the settings
`net.<interface>.address` (an address such as `"10.0.0.1/24"`, `"dhcp"` or `"none"`).

Every computer has a hostname (the `net.hostname` setting, or its label) and answers to `<hostname>.local`. Other names
are looked up in the `net.hosts` setting, then asked of DNS servers (the `dnsd` program): those in the `net.dns`
setting, then those from DHCP, then those a phone's cellular network gives it.

Computers on different networks reach each other through routers: computers with several interfaces and
`net.forwarding` on. Hosts send everything they can't reach directly to their gateway (from DHCP, or the `net.gateway`
setting). Routers learn routes from each other with `net.rip`, or are given them with `net.routes`; the `route` program
sets these. `net.firewall` holds rules for which packets a router forwards.

A wired modem is one interface. A wireless or ender modem is one interface on the high band (2.4GHz, channels
24000-24834) by default. Set `net.<name>.band` to `"low"` to use the low band (VHF, 136-174MHz, channels 1360-1739)
instead, which goes further through walls and over hills.
An interface on the other band of the same modem can be added by setting `net.<name>:low.address` (or
`net.<name>:high.address`).

For a link of their own, radios can instead share one channel: set `net.<name>.channel` to the same channel on each
(a channel's number is its frequency in units of 100kHz, so channel 1450 is 145MHz). Every computer on it sends and
listens on that channel. Channels from 300 to 65532 can be used. One in a cellular band is the link's on that modem: a
phone there can't listen for cells on it, nor a cell use it as its uplink. Like the band, it takes effect when the
computer starts.

Programs talk with datagrams ([`net.udp`]), single messages which may be lost, or connections ([`net.tcp`]), which
deliver messages in order and exactly once, resending any which are lost. [`net.stream`] reads and writes bytes over a
connection, like a file.

> [!WARNING]
> Datagrams and plain connections aren't encrypted or authenticated: anyone in range can read them, or pretend to be
> any computer. Use secure connections ([`net.secure`]) for anything which matters.

@module net
@usage Send a message to another computer, and print its reply.

```lua
local socket = net.udp.open()
socket:send("other-computer.local", 7000, "Hello!")
print(socket:receive(5))
socket:close()
```
]]

local expect = dofile("rom/modules/main/cc/expect.lua").expect
local files = dofile("rom/modules/main/cc/internal/net/files.lua")
local checks = dofile("rom/modules/main/cc/internal/net/checks.lua")

local DEFAULT_PREFIX = 24
local CHANNEL_CHECK_INTERVAL = 5
local MAX_ERRORS = 16
local DEFAULT_TIMEOUT = 2
local PORT_ERROR = checks.PORT_ERROR
local CONNECT_TIMEOUT = 5
local HANDSHAKE_TIMEOUT = 5


local stack, address, bands, dhcp, dns, rip, connections, streams, secure_connections, certificates, links, trust_store
local running
local rip_instance, rip_config
local add_modem, apply_routing, make_cellular, env_require
-- The cellular part of the API (see `cc.internal.net.cell.api`), made once the stack is loaded.
local cellular_api
local errors = {}
local services = {}
local cache = {}

-- Remember an error, rather than printing it over whatever the user is doing.
local function log_error(err)
    if #errors >= MAX_ERRORS then table.remove(errors, 1) end
    errors[#errors + 1] = tostring(err)
end

local function hostname()
    local configured = settings.get("net.hostname")
    return dhcp.clean_hostname(configured) or dhcp.clean_hostname(os.getComputerLabel())
        or "computer-" .. os.getComputerID()
end

local function load()
    if stack then return stack end

    -- APIs can't use require, so make our own, much as the shell does for programs.
    local env = setmetatable({}, { __index = _ENV })
    env.require, env.package = dofile("rom/modules/main/cc/require.lua").make(env, "/")
    env_require = env.require
    address = env.require("cc.net.address")
    bands = env.require("cc.internal.net.bands")
    dhcp = env.require("cc.internal.net.dhcp")
    dns = env.require("cc.internal.net.dns")
    rip = env.require("cc.internal.net.rip")
    connections = env.require("cc.internal.net.tcp")
    streams = env.require("cc.internal.net.stream")
    secure_connections = env.require("cc.internal.net.secure")
    links = env.require("cc.internal.net.link")
    certificates = env.require("cc.internal.net.certificate")
    trust_store = env.require("cc.internal.net.trust")

    settings.define("net.enabled", {
        description = "Run the network stack.",
        default = true,
        type = "boolean",
    })
    settings.define("net.hostname", {
        description = "This computer's name on the network. The computer's label is used if this isn't set.",
        type = "string",
    })
    settings.define("net.dns", {
        description = "DNS servers to use as well as any from DHCP, separated by commas.",
        type = "string",
    })
    settings.define("net.domain", {
        description = "The domain to look names without dots up in, if DHCP doesn't give one.",
        type = "string",
    })
    settings.define("net.hosts", {
        description = "Fixed names, as a table of names to addresses.",
        type = "table",
    })
    settings.define("net.forwarding", {
        description = "Forward packets between networks, making this computer a router.",
        default = false,
        type = "boolean",
    })
    settings.define("net.gateway", {
        description = "The router to send packets for other networks to, if DHCP doesn't give one.",
        type = "string",
    })
    settings.define("net.routes", {
        description = "Fixed routes, as a list of strings such as \"10.5.0.0/16 via 10.4.0.1\".",
        type = "table",
    })
    settings.define("net.rip", {
        description = "Learn routes from other routers, and tell them ours.",
        default = false,
        type = "boolean",
    })
    settings.define("net.rip.default", {
        description = "Tell other routers that this one is the way to everywhere else.",
        default = false,
        type = "boolean",
    })
    settings.define("net.rip.key", {
        description = "A key shared by every router, to sign routing updates and ignore unsigned ones.",
        type = "string",
    })
    settings.define("cell.bar", {
        description = "Show the cell status bar at the top of the screen, from when the computer starts, once it has a SIM.",
        default = true,
        type = "boolean",
    })
    settings.define("net.firewall", {
        description = "Rules for which packets a router forwards. Use the firewall program to change them.",
        type = "table",
    })

    stack = env.require("cc.internal.net.stack").new {
        id = os.getComputerID(),
        clock = os.clock,
        epoch = function() return os.epoch("utc") end,
        crypto = crypto,
        transmit = function(modem, channel, reply, frame)
            -- A modem which fails (for instance, because it was just removed) loses the frame, like a real network.
            local ok, err = pcall(peripheral.call, modem, "transmit", channel, reply, frame)
            if not ok then log_error(err) end
        end,
        open = function(modem, channel)
            local ok, err = pcall(peripheral.call, modem, "open", channel)
            if not ok then log_error(err) end
        end,
        close = function(modem, channel)
            -- Rednet may listen on this computer's ID channel and its broadcast channels too: leave those open.
            if channel == os.getComputerID() % 65500 or channel >= 65533 then return end
            pcall(peripheral.call, modem, "close", channel)
        end,
        wake = os.queueEvent,
        log = log_error,
    }
    dns.respond(stack, { hostname = hostname, services = services })
    connections.attach(stack)
    apply_routing()

    cellular_api = make_cellular()
    for _, name in ipairs(peripheral.getNames()) do add_modem(name) end
    pcall(cellular_api.start_phone)
    return stack
end

-- Open the channels an interface listens on again. The stack opens them itself as it starts listening; this is for
-- when another program has closed them.
local function open_channels(interface)
    for channel in pairs(interface.listen or {}) do peripheral.call(interface.modem, "open", channel) end
end

local function stop_dhcp(name, release)
    local client = dhcp.client(stack, name)
    if client then client:stop(release) end
    stack:remove_routes(function(route) return route.source == "dhcp" and route.interface == name end)
end

-- Parse "10.5.0.0/16 via 10.4.0.1", optionally followed by "metric 3".
local function parse_route(text)
    if type(text) ~= "string" then return nil, "Routes must be strings" end
    local network, gateway, rest = text:match("^%s*(%S+)%s+via%s+(%S+)%s*(.-)%s*$")
    local metric = rest and (rest == "" and 1 or tonumber(rest:match("^metric%s+(%d+)$")))
    local addr, prefix = address.parse(network or "")
    local hop = address.parse(gateway or "")
    if not addr or not prefix or not hop or not metric then
        return nil, ("Invalid route %q: expected something like \"10.5.0.0/16 via 10.4.0.1\""):format(text)
    end
    return { network = addr, prefix = prefix, gateway = hop, metric = metric, source = "static" }
end

local function parse_network(text)
    if text == nil then return nil end
    local addr, prefix = address.parse(text)
    if not addr then error(prefix, 0) end
    return addr, prefix or 32
end

-- Turn the net.firewall setting into rules the stack understands.
local function firewall_rules()
    local rules = {}
    for i, rule in ipairs(settings.get("net.firewall") or {}) do
        local ok, err = pcall(function()
            if type(rule) ~= "table" or (rule.action ~= "allow" and rule.action ~= "deny") then
                error("expected an action of allow or deny", 0)
            end
            -- The setting may have been changed by hand, so check what the firewall program would.
            if rule.proto ~= nil and not checks.is_protocol(rule.proto) then error("expected a protocol of udp, tcp or icmp", 0) end
            local port = rule.port ~= nil and tonumber(rule.port) or nil
            if rule.port ~= nil and not checks.is_port(port) then error(PORT_ERROR, 0) end
            if rule.on ~= nil and type(rule.on) ~= "string" then error("expected an interface's name", 0) end
            local src, src_prefix = parse_network(rule.from)
            local dst, dst_prefix = parse_network(rule.to)
            rules[#rules + 1] = {
                action = rule.action, proto = rule.proto, port = port, interface = rule.on,
                src = src, src_prefix = src_prefix, dst = dst, dst_prefix = dst_prefix,
            }
        end)
        if not ok then log_error(("Firewall rule %d: %s"):format(i, err)) end
    end
    return rules
end

-- Apply the routing settings: forwarding, fixed routes, the routing protocol and the firewall.
function apply_routing()
    stack:set_forwarding(settings.get("net.forwarding") == true)

    stack:remove_routes(function(route) return route.source == "static" end)
    local gateway = settings.get("net.gateway")
    if type(gateway) == "string" and address.parse(gateway) then
        stack:add_route { network = 0, prefix = 0, gateway = address.parse(gateway), metric = 1, source = "static" }
    end
    for _, text in ipairs(settings.get("net.routes") or {}) do
        local route, err = parse_route(text)
        if route then stack:add_route(route) else log_error(err) end
    end

    -- Only restart the routing protocol if its own settings changed: restarting forgets every learned route, which
    -- would cut off traffic through this router until it learns them again.
    local enabled, default, key = settings.get("net.rip") == true, settings.get("net.rip.default") == true, settings.get("net.rip.key")
    local config = ("%s/%s/%s"):format(enabled, default, key or "")
    if rip_instance and config == rip_config then
        rip_instance:trigger() -- Fixed routes may have changed.
    else
        if rip_instance then
            rip_instance:stop()
            rip_instance = nil
        end
        rip_config = config
        if enabled and key and not crypto then
            -- Running without the key would accept routes from anyone, which the key is there to stop.
            log_error("Cannot start routing: net.rip.key needs the crypto API, which is disabled.")
        elseif enabled then
            local ok, result = pcall(rip.start, stack, {
                default = default, key = key, hmac = key and crypto.hmac, equals = key and crypto.equals,
            })
            if ok then rip_instance = result else log_error("Cannot start routing: " .. tostring(result)) end
        end
    end

    stack:set_firewall(firewall_rules())
end

-- Check that a timeout, if there is one, can be waited for: a number of seconds which isn't negative, infinite or NaN.
-- Call it after `expect`, from the function the timeout was given to.
local function check_timeout(index, timeout)
    if timeout ~= nil and not (timeout >= 0 and timeout < math.huge) then
        error(("bad argument #%d (invalid timeout)"):format(index), 3)
    end
end

local is_port = checks.is_port

-- Apply an address setting to an interface: "dhcp", "none", or an address. Without a setting, wired interfaces use
-- DHCP, and radios (wireless and ender modems) stay quiet.
local function apply_mode(name, mode)
    if mode == nil then
        local interface = stack.interfaces[name]
        mode = interface and interface.kind == "wired" and "dhcp" or "none"
    end

    if mode == "dhcp" then
        local client = dhcp.client(stack, name)
        if not client then
            stack:set_address(name, nil)
            dhcp.start(stack, name, {
                hostname = hostname,
                on_change = function(client)
                    -- A gateway from DHCP becomes this interface's default route.
                    stack:remove_routes(function(route) return route.source == "dhcp" and route.interface == name end)
                    local gateway = client.lease and client.lease.gateway
                    if gateway then
                        stack:add_route { network = 0, prefix = 0, gateway = gateway, interface = name, metric = 10, source = "dhcp" }
                    end
                    os.queueEvent("net_interface", name, "address")
                end,
            })
        end
        return true
    elseif mode == "none" or mode == "off" then
        stop_dhcp(name, true)
        stack:set_address(name, nil)
        return true
    end

    local addr, prefix = address.parse(mode)
    if not addr then return nil, prefix end
    prefix = prefix or DEFAULT_PREFIX
    if prefix < 1 then return nil, "The prefix length must be from 1 to 32" end
    local usable, why = address.check_host(addr, prefix)
    if not usable then return nil, why end
    stop_dhcp(name, true)
    stack:set_address(name, addr, prefix)
    return true
end

-- Apply an address setting (see `apply_mode`), and say so with a `net_interface` event if the address changed. DHCP
-- says so itself when it gets one.
local function apply(name, mode)
    local interface = stack.interfaces[name]
    local before, before_prefix = interface and interface.address, interface and interface.prefix
    local ok, err = apply_mode(name, mode)
    if ok and interface and (interface.address ~= before or interface.prefix ~= before_prefix) then
        os.queueEvent("net_interface", name, "address")
    end
    return ok, err
end

-- Encrypt an interface with its passphrase, if it has one. If it should be encrypted but can't be, it sends and accepts
-- nothing, rather than sending in the clear.
local function apply_passphrase(name, passphrase)
    if passphrase == nil then
        stack:set_link_key(name, nil)
    elseif type(passphrase) ~= "string" or passphrase == "" then
        log_error(("The passphrase for %s must be text"):format(name))
        stack:set_link_key(name, false)
    elseif not crypto then
        log_error(("%s has a passphrase, but the crypto API is turned off, so it can't be used"):format(name))
        stack:set_link_key(name, false)
    else
        stack:set_link_key(name, links.derive(crypto, passphrase))
    end
end

local function add_interface(name, modem, kind, band)
    stack:add_interface(name, modem, kind, band)
    -- Before the address, so the first announcement is encrypted too.
    apply_passphrase(name, settings.get("net." .. name .. ".psk"))
    local ok, err = apply(name, settings.get("net." .. name .. ".address"))
    if not ok then log_error(("Bad address for %s: %s"):format(name, err)) end
    os.queueEvent("net_interface", name, "up")
end

local function setup_modem(name)
    if not peripheral.hasType(name, "modem") or stack:has_modem(name) then return end

    if not peripheral.call(name, "isWireless") then return add_interface(name, name, "wired", "high") end

    -- Ender modems are radios with both bands too, whose signal also appears in other dimensions.
    local ok, ender = pcall(peripheral.call, name, "isInterdimensional")
    local kind = ok and ender and "ender" or "wireless"

    local primary = settings.get("net." .. name .. ".band") == "low" and "low" or "high"
    -- A channel of its own instead, if it's set to one which can be used. One which can't is said, and the modem uses
    -- its band: failing here would take the modem's other interfaces (a phone's, say) with it.
    local plan, channel = primary, settings.get("net." .. name .. ".channel")
    if channel ~= nil then
        local usable, why = bands.check_link_channel(channel)
        if usable then plan = channel else log_error(("Bad channel for %s: %s"):format(name, why)) end
    end
    add_interface(name, name, kind, plan)

    local other = primary == "low" and "high" or "low"
    if settings.get("net." .. name .. ":" .. other .. ".address") ~= nil then
        -- Which may want a channel the first already has.
        local ok, err = pcall(add_interface, name .. ":" .. other, name, kind, other)
        if not ok then log_error(("Cannot add %s:%s: %s"):format(name, other, tostring(err))) end
    end
end

local function remove_modem(name)
    for _, interface in ipairs(stack:remove_modem(name)) do
        stop_dhcp(interface, false)
        os.queueEvent("net_interface", interface, "down")
    end
end

-- Set up the interfaces for a modem, if `name` is one. Peripherals which claim to be modems but don't behave like ours
-- (such as other mods' modems) are skipped.
function add_modem(name)
    local ok, err = pcall(setup_modem, name)
    if not ok then
        log_error(("Cannot use modem %s: %s"):format(name, tostring(err)))
        stack:remove_modem(name)
    end
    -- A phone whose modem was missing can start now, and a phone or cell whose modem went away (or was replaced, as
    -- when its block is moved) can go back on the air.
    if cellular_api then
        ok, err = pcall(cellular_api.start_phone)
        if not ok then log_error(err) end
        ok, err = pcall(cellular_api.restore_interfaces)
        if not ok then log_error(err) end
    end
end

-- Start something which finishes by calling a callback, then wait for it. The stack's background process does the
-- work, so this just waits for the callback to be called. If it's called at once, there's nothing to wait for, and no
-- event is queued: one which nobody pulled would take a place in the event queue.
local function await(start)
    local done, waiting, results = false, false, nil
    start(function(...)
        done, results = true, table.pack(...)
        if waiting then os.queueEvent("net_done") end
    end)
    waiting = true
    while not done do os.pullEvent("net_done") end
    return table.unpack(results, 1, results.n)
end

local function resolver_options()
    local servers, domain = {}, settings.get("net.domain")
    for server in (settings.get("net.dns") or ""):gmatch("[^,%s]+") do
        local addr = address.parse(server)
        if addr then servers[#servers + 1] = addr end
    end
    for _, client in pairs(dhcp.running(stack)) do
        local lease = client.lease
        if lease then
            for _, server in ipairs(lease.dns) do servers[#servers + 1] = server end
            domain = domain or lease.domain
        end
    end
    -- And those a cellular network gives its phone, last.
    local cellular_dns = cellular_api and cellular_api.phone_dns()
    if cellular_dns then
        for _, server in ipairs(cellular_dns.servers or {}) do
            local addr = address.parse(server)
            if addr then servers[#servers + 1] = addr end
        end
        domain = domain or cellular_dns.domain
    end

    local hosts = {}
    for name, value in pairs(settings.get("net.hosts") or {}) do
        if type(name) == "string" and type(value) == "string" then hosts[dns.normalise(name)] = value end
    end
    return { hosts = hosts, servers = servers, domain = domain, hostname = hostname(), cache = cache }
end

-- Resolve a name (or address) to a number. An address needs no looking up, which matters for datagrams: each one sent
-- to an address would otherwise read the settings and every DHCP lease first.
local function resolve_number(name)
    local s = load()
    local literal = address.parse(dns.normalise(name))
    if literal then return literal end
    return await(function(callback) dns.resolve(s, name, resolver_options(), callback) end)
end

--- Run the network stack. This is started when the computer starts, and never returns, so there's no need to call it
-- yourself.
function run()
    if running then error("net is already running", 2) end
    running = true

    -- If this function ever returned or errored, the shell would stop and the computer shut down. So if anything goes
    -- wrong starting up, just do nothing.
    local ok, s = pcall(load)
    if not ok or not settings.get("net.enabled") then
        if not ok then log_error(s) end
        while true do os.pullEventRaw() end
    end

    -- Start a cellular network's core, and a cell, if this computer is one.
    local started, start_err = pcall(cellular_api.start_cellular)
    if not started then log_error(start_err) end

    local timer, timer_at
    local channel_check, channel_check_at = os.startTimer(CHANNEL_CHECK_INTERVAL), os.clock() + CHANNEL_CHECK_INTERVAL

    local function handle(event, a, b, c, d, e, f)
        if event == "modem_message" then
            s:receive(a, b, d, f, e)
        elseif event == "timer" then
            if a == timer then
                timer, timer_at = nil, nil
                s:tick()
            elseif a == channel_check then
                -- Other programs may close our channels (for instance with closeAll), so reopen them.
                for _, interface in pairs(s.interfaces) do
                    -- Virtual interfaces have no modem.
                    if interface.modem and peripheral.isPresent(interface.modem) then open_channels(interface) end
                end
                channel_check, channel_check_at = os.startTimer(CHANNEL_CHECK_INTERVAL), os.clock() + CHANNEL_CHECK_INTERVAL
            end
        elseif event == "peripheral" then
            add_modem(a)
        elseif event == "peripheral_detach" then
            remove_modem(a)
        end
    end

    while true do
        local event = table.pack(os.pullEventRaw())
        local ok, err = pcall(function()
            handle(table.unpack(event, 1, event.n))

            -- Then the cellular services, which may use the network as programs do.
            cellular_api.resume(table.unpack(event, 1, event.n))

            -- Keep one timer, for when the stack next has something to do, and when it should fire (which is now, for
            -- a deadline which has passed). A nearer deadline replaces it, and the one it replaces is cancelled, so
            -- timers never pile up. Events are lost when a computer's event queue is full, timers included: one which
            -- is well overdue isn't coming, so it's replaced too, or the network stack would stop.
            local now = os.clock()
            local deadline = s:next_deadline()
            if deadline then
                local at = math.max(deadline, now)
                if not timer_at or at < timer_at or now > timer_at + 1 then
                    if timer then os.cancelTimer(timer) end
                    timer, timer_at = os.startTimer(at - now), at
                end
            end
            if now > channel_check_at + CHANNEL_CHECK_INTERVAL then
                os.cancelTimer(channel_check)
                channel_check, channel_check_at = os.startTimer(CHANNEL_CHECK_INTERVAL), now + CHANNEL_CHECK_INTERVAL
            end
        end)
        if not ok then log_error(err) end
    end
end

--[[- Get this computer's network interfaces.

@treturn { {
    name = string, kind = string, band = string, channel? = number, address? = string, prefix? = number,
    config = string, dhcp? = string, lease? = number, link_local = boolean,
    duplicate = boolean, id = number, unicast = number, broadcast = number, neighbours = number,
    frames_in = number, frames_out = number, dropped = number
}... } Each interface:

 - `name`: The interface's name, which is usually the modem's peripheral name.
 - `kind`: `"wired"`, `"wireless"` or `"ender"`.
 - `band`: `"high"` or `"low"`, or `"channel"` for a channel of its own. Only meaningful for wireless modems.
 - `channel`: The channel of its own, if it has one (from the `net.<name>.channel` setting).
 - `address`, `prefix`: The interface's address and prefix length, if it has one.
 - `config`: How the address is set: `"dhcp"`, `"static"` or `"none"`.
 - `dhcp`: For DHCP, what the client is doing: `"discovering"`, `"requesting"`, `"bound"`, `"renewing"` or
   `"link-local"` (no server answered).
 - `lease`: For a DHCP lease, how many seconds are left.
 - `link_local`: Whether the address is a link-local one, chosen without a DHCP server.
 - `duplicate`: Whether another computer is using the same address. The interface isn't used if so.
 - `id`: This computer's ID, which is its address on the link.
 - `unicast`, `broadcast`: The channels the interface listens on.
 - `neighbours`: How many computers it has talked to directly.
 - `frames_in`, `frames_out`, `dropped`: Statistics.
]]
function interfaces()
    local s = load()
    local result = s:interface_info()
    for _, info in ipairs(result) do
        local client = dhcp.client(s, info.name)
        if client then
            local state = client:info()
            info.config, info.dhcp, info.lease = "dhcp", state.state, state.expires
        else
            info.config = info.address and "static" or "none"
        end
        local interface = s.interfaces[info.name]
        info.link_local = interface.address ~= nil and address.contains(0xA9FE0000, 16, interface.address)
    end
    return result
end

--[[- Set how an interface gets its address. This lasts until the computer restarts: use `ifconfig` to keep it.

@tparam string interface The interface's name.
@tparam string|nil addr An address and prefix length, such as `"10.0.0.1/24"`; `"dhcp"` to ask a DHCP server; or
`nil` (or `"none"`) for no address. Without a prefix length, `/24` is assumed.
@throws If there is no such interface, or the address is invalid.
]]
function setAddress(interface, addr)
    expect(1, interface, "string")
    expect(2, addr, "string", "nil")
    local s = load()
    if not s.interfaces[interface] then error("No interface named '" .. interface .. "'", 2) end

    if addr == "dhcp" then stop_dhcp(interface, false) end
    local ok, err = apply(interface, addr or "none")
    if not ok then error(err, 2) end
end

--[[- Encrypt everything sent on an interface with a passphrase, and only accept what's encrypted with the same one.
Every computer on the link needs the same passphrase, much like a Wi-Fi password. This keeps others off the network,
but anyone with the passphrase can read everything sent with it, so use secure connections for anything sensitive.

To keep it when the computer restarts, set `net.<interface>.psk` too (the `ifconfig` program does both).

@tparam string interface The interface's name.
@tparam string|nil passphrase The passphrase, or `nil` to stop encrypting.
@throws If there is no such interface.
]]
function setPassphrase(interface, passphrase)
    expect(1, interface, "string")
    expect(2, passphrase, "string", "nil")
    local s = load()
    local found = s.interfaces[interface]
    if not found then error("No interface named '" .. interface .. "'", 2) end

    apply_passphrase(interface, passphrase)
    -- Announce our address again, so the computers which share the passphrase hear it.
    if found.address then s:set_address(interface, found.address, found.prefix) end
end

--[[- Get an interface's address.

@tparam string interface The interface's name.
@treturn string|nil The address, with its prefix length, such as `"10.0.0.1/24"`.
]]
function getAddress(interface)
    expect(1, interface, "string")
    local found = load().interfaces[interface]
    return found and found.address and address.format(found.address, found.prefix)
end

--- Get this computer's hostname: the `net.hostname` setting, or else its label, made safe for a name.
--
-- @treturn string The hostname. The computer answers to this name followed by `.local`.
function getHostname()
    load()
    return hostname()
end

--[[- Get the computers this one has talked to directly.

@treturn { { interface = string, address = string, id = number, expires = number, signal? = number }... } Each
neighbour's interface, address, computer ID, how many seconds until it's forgotten, and the signal strength of the last
radio message from it.
]]
function neighbours()
    return load():neighbour_info()
end

--[[- Find the address for a name.

Names are looked up in this order: addresses (which are returned as they are), the `net.hosts` setting, this computer's
own name, names ending in `.local` (asked of every computer on the local network), and then DNS servers. A name without
dots is tried in the search domain, then as a `.local` name.

@tparam string name The name, such as `"bank.home"` or `"turtle-7.local"`.
@treturn[1] string The address.
@treturn[2] nil If the name couldn't be found.
@treturn[2] string Why not.
@usage Find another computer's address.

```lua
print(net.resolve("my-friend.local"))
```
]]
function resolve(name)
    expect(1, name, "string")
    local addr, err = resolve_number(name)
    if not addr then return nil, err end
    return address.format(addr)
end

--[[- Offer a service on the local network, so other computers can find it with [`net.lookup`].

@tparam string service The service's name, such as `"chat"`.
@tparam number port The port the service listens on.
]]
function host(service, port)
    expect(1, service, "string")
    expect(2, port, "number")
    if not is_port(port) then error("bad argument #2 (" .. PORT_ERROR .. ")", 2) end
    load()
    services[dns.normalise(service)] = port
end

--- Stop offering a service.
--
-- @tparam string service The service's name.
function unhost(service)
    expect(1, service, "string")
    load()
    services[dns.normalise(service)] = nil
end

--[[- Find every computer offering a service on the local network.

@tparam string service The service's name.
@tparam[opt=1] number timeout How long to wait for answers, in seconds.
@treturn { { host = string, address = string, port = number }... } Each computer which answered, with its name,
address and the service's port.
@usage Find chat servers.

```lua
for _, server in ipairs(net.lookup("chat")) do print(server.host, server.address, server.port) end
```
]]
function lookup(service, timeout)
    expect(1, service, "string")
    expect(2, timeout, "number", "nil")
    check_timeout(2, timeout)
    local s = load()
    local results = await(function(callback) dns.lookup(s, service, timeout or 1, callback) end)
    for _, result in ipairs(results) do result.address = address.format(result.address) end
    return results
end

--[[- Get the routing table.

@treturn { { network = string, gateway? = string, interface? = string, metric = number, source = string, expires? = number }... }
Each route: the network it leads to (such as `"10.5.0.0/16"`); the router to send to (or none for our own networks);
the interface; the cost; where it came from (`"connected"`, `"static"`, `"dhcp"` or `"rip"`); and for learned routes, how
many seconds until it's forgotten unless refreshed.
]]
function routes()
    local result = {}
    for i, route in ipairs(load():route_info()) do
        result[i] = {
            network = address.format(route.network, route.prefix),
            gateway = route.gateway and address.format(route.gateway),
            interface = route.interface, metric = route.metric, source = route.source, expires = route.expires,
        }
    end
    return result
end

--- Apply changes to the routing settings (`net.forwarding`, `net.gateway`, `net.routes`, `net.rip` and its options,
-- and `net.firewall`) without restarting.
function reload()
    load()
    apply_routing()
end

--[[- Send an echo request to another computer and wait for its reply.

@tparam string target The computer's name or address. A broadcast address gets the first reply from anyone.
@tparam[opt=2] number timeout How long to wait, in seconds.
@tparam[opt=32] number ttl How many routers the request may pass, from 1 to 255. Lower values find the routers on the way, as
`traceroute` does.
@treturn[1] number The round trip time, in seconds.
@treturn[1] number The reply's remaining time to live.
@treturn[1] string The address the reply came from.
@treturn[2] nil If there was no reply.
@treturn[2] string Why not, such as `"Timed out"`, `"Host unreachable"` or `"TTL expired"`.
@treturn[2] string|nil The address of the router which reported the error, if one did.
@usage Check another computer can be reached.

```lua
local time, err = net.ping("10.0.0.2")
if time then print(("Reply in %d ms"):format(time * 1000)) else print(err) end
```
]]
function ping(target, timeout, ttl)
    expect(1, target, "string")
    expect(2, timeout, "number", "nil")
    expect(3, ttl, "number", "nil")
    check_timeout(2, timeout)
    if ttl and not (ttl % 1 == 0 and ttl >= 1 and ttl <= 255) then
        error("bad argument #3 (TTL must be a whole number from 1 to 255)", 2)
    end
    local s = load()

    local dst, err = resolve_number(target)
    if not dst then return nil, err end

    local id
    id, err = s:echo(dst, nil, ttl)
    if not id then return nil, err end

    local timer = os.startTimer(timeout or DEFAULT_TIMEOUT)
    while true do
        local event, arg = os.pullEvent()
        if event == "net_echo" and arg == id then
            os.cancelTimer(timer)
            local result = s:echo_result(id)
            s:forget_echo(id)
            if result.error then return nil, result.error, result.from and address.format(result.from) end
            return result.rtt, result.ttl, address.format(result.from)
        elseif event == "timer" and arg == timer then
            s:forget_echo(id)
            return nil, "Timed out"
        end
    end
end

local Pinger = {}
Pinger.__index = Pinger

--[[- Send the next echo request.

@treturn[1] number Its sequence number: 1 for the first, and so on.
@treturn[1] string|nil Why it couldn't be sent, if it couldn't, such as `"Network unreachable"`. A request which
couldn't be sent still uses up a sequence number, so that the next one says how many were tried.
@treturn[2] nil If the pinger is closed (or sent nothing for a minute, so was closed).
@treturn[2] string Why not.
]]
function Pinger:send()
    local seq, err = load():echo_next(self.id, self.address, self.ttl)
    if not seq then return nil, "Pinger is closed" end
    return seq, err
end

--[[- Wait for the next reply to any of the requests sent, or the next error about one.

@tparam[opt] number timeout How long to wait, in seconds. Waits forever if not given.
@treturn[1] table The reply: `seq`, the sequence number of the request it answers; `from`, the address it came from;
and either `time` (the round trip time, in seconds), `ttl` (its remaining time to live) and `duplicate` (whether that
request was answered before), or `error`, such as `"Host unreachable"` or `"TTL expired"`, from a router on the way.
@treturn[2] nil If nothing came in time, or the pinger is closed.
]]
function Pinger:receive(timeout)
    expect(1, timeout, "number", "nil")
    check_timeout(1, timeout)
    local s = load()
    local timer = timeout and os.startTimer(timeout)
    while true do
        local reply = s:echo_take(self.id)
        if reply then
            if timer then os.cancelTimer(timer) end
            return {
                seq = reply.seq, from = address.format(reply.from), time = reply.rtt, ttl = reply.ttl,
                duplicate = reply.duplicate, error = reply.error,
            }
        end
        if not s:echo_result(self.id) then
            if timer then os.cancelTimer(timer) end
            return nil
        end

        local event, arg = os.pullEvent()
        if event == "timer" and arg == timer then return nil end
    end
end

--- Get the address the requests go to.
--
-- @treturn string The address.
function Pinger:getAddress()
    return address.format(self.address)
end

--- Close the pinger: replies which come after are ignored.
function Pinger:close()
    load():forget_echo(self.id)
end

--[[- Ping another computer again and again, as the `ping` program does. Each `send` sends an echo request with the next
sequence number, and `receive` waits for the next reply. Unlike [`net.ping`], nothing times out: replies which come
late, out of order or more than once are all received, as they show how the network is doing. Close the pinger once
done with it.

@tparam string target The computer's name or address. A broadcast address gets replies from everyone, each after the
first marked as a duplicate.
@tparam[opt=32] number ttl How many routers the requests may pass, from 1 to 255.
@treturn[1] table The pinger, with `send`, `receive`, `getAddress` and `close` methods.
@treturn[2] nil If the name couldn't be looked up.
@treturn[2] string Why not, such as `"Name not found"`.
@usage Ping a computer three times, a second apart, and show each reply.

```lua
local pinger = assert(net.pinger("10.0.0.2"))
for _ = 1, 3 do
    pinger:send()
    local reply = pinger:receive(1)
    if reply and reply.time then
        print(("Reply to %d in %d ms"):format(reply.seq, reply.time * 1000))
    elseif reply then
        print(("%d: %s"):format(reply.seq, reply.error))
    end
end
pinger:close()
```
]]
function pinger(target, ttl)
    expect(1, target, "string")
    expect(2, ttl, "number", "nil")
    if ttl and not (ttl % 1 == 0 and ttl >= 1 and ttl <= 255) then
        error("bad argument #2 (TTL must be a whole number from 1 to 255)", 2)
    end
    local s = load()

    local dst, err = resolve_number(target)
    if not dst then return nil, err end
    return setmetatable({ id = s:echo_series(), address = dst, ttl = ttl }, Pinger)
end

local Socket = {}
Socket.__index = Socket

--[[- Send a datagram from this socket. Sending to a name waits while the name is looked up, so do that in a program,
not in something which must not wait.

@tparam string target The name or address to send to. The broadcast address (`255.255.255.255`) reaches every
computer on the local network.
@tparam number port The port to send to.
@param data The data: the same values a connection's messages may be (see [`net.tcp`]'s `send`), or nothing.
@tparam[opt] string interface For broadcasts, the only interface to send on.
@tparam[opt] string source The address to send from, which must be one of this computer's, rather than that of the
interface it goes out on. A server on several networks answers from the address it was asked at (which `receive`
gives), as whoever asked expects an answer from there.
@treturn[1] true If it was sent. Datagrams may still be lost.
@treturn[2] nil If it couldn't be sent.
@treturn[2] string Why not, such as `"Network unreachable"` or `"Can't send a function"`.
]]
function Socket:send(target, port, data, interface, source)
    expect(1, target, "string")
    expect(2, port, "number")
    expect(4, interface, "string", "nil")
    expect(5, source, "string", "nil")
    if self.socket.closed then return nil, "Socket is closed" end
    if not is_port(port) then return nil, PORT_ERROR end

    local src
    if source then
        local prefix
        src, prefix = address.parse(source)
        if not src or prefix then return nil, source .. " isn't an address" end
    end

    local dst, err = resolve_number(target)
    if not dst then return nil, err end
    return stack:udp_send(self.socket, dst, port, data, interface, src)
end

--[[- Wait for a datagram to arrive.

@tparam[opt] number timeout How long to wait, in seconds. Waits forever if not given.
@return[1] The datagram's data.
@treturn[1] string The address it came from.
@treturn[1] number The port it came from.
@treturn[1] string The interface it arrived on.
@treturn[1] string The address it was sent to: one of this computer's, or a broadcast address.
@treturn[2] nil If nothing arrived in time, or the socket is closed.
@treturn[2] string Why not: `"Timed out"` or `"Socket is closed"`.
]]
function Socket:receive(timeout)
    expect(1, timeout, "number", "nil")
    check_timeout(1, timeout)
    local queue = self.socket.queue
    local timer = timeout and os.startTimer(timeout)
    while true do
        local item = table.remove(queue, 1)
        if item then
            if timer then os.cancelTimer(timer) end
            return item.data, address.format(item.from), item.port, item.interface, address.format(item.to)
        end
        if self.socket.closed then
            if timer then os.cancelTimer(timer) end
            return nil, "Socket is closed"
        end

        local event, arg = os.pullEvent()
        if event == "timer" and arg == timer then return nil, "Timed out" end
    end
end

--- Get the port this socket is bound to.
--
-- @treturn number The port.
function Socket:getPort()
    return self.socket.port
end

--- Close this socket, freeing its port.
function Socket:close()
    stack:udp_close(self.socket)
end

--[[- Datagram sockets, for sending messages without connections. Datagrams may be lost, and nothing tells you if they
are, much like UDP.

@usage A server which echoes back anything it receives on port 7.

```lua
local socket = net.udp.open(7)
while true do
    local data, from, port = socket:receive()
    socket:send(from, port, data)
end
```
]]
udp = {
    --[[- Open a datagram socket. Close it once you're done, so its port is freed.

    @tparam[opt] number port The port to listen on, or `nil` for any free port. Servers usually pick a port; clients
    usually don't.
    @treturn[1] table The socket, with `send`, `receive`, `getPort` and `close` methods.
    @treturn[2] nil If the port is already in use, or isn't a port.
    @treturn[2] string An error message.
    ]]
    open = function(port)
        expect(1, port, "number", "nil")
        if port ~= nil and not is_port(port) then return nil, PORT_ERROR end
        local socket, err = load():udp_open(port)
        if not socket then return nil, err end
        return setmetatable({ socket = socket }, Socket)
    end,
}

local Connection = {}
Connection.__index = Connection

--[[- Send a message. Waits while the other side is behind, so a fast sender can't swamp a slow receiver.

Any value [`cc.net.codec`] can encode works, up to about 60 KiB: strings, numbers, booleans, and tables of them up to 60
deep. Modems quietly drop functions from what they send. Connections and datagrams don't: a message which can't be
sent whole is refused, and the connection carries on. That goes for functions, tables which contain themselves, and
tables used as keys, which encrypted links couldn't carry. Use [`net.stream`] to send more data than fits in one
message.

@param value The message.
@treturn[1] true If it was queued. It's delivered unless the connection fails.
@treturn[2] nil If it couldn't be sent.
@treturn[2] string Why not, such as `"Connection closed"`, `"Connection reset"`, `"Message too large"` or
`"Can't send a table which contains itself"`.
]]
function Connection:send(value)
    while true do
        local ok, err = self.connection:send(value)
        if ok then return true end
        if err ~= "Full" then return nil, err end
        os.pullEvent()
    end
end

--[[- Wait for the next message.

@tparam[opt] number timeout How long to wait, in seconds. Waits until something arrives if not given.
@return[1] The message.
@treturn[2] nil If the other side has closed, and every message has been received.
@treturn[3] nil If nothing arrived in time, or the connection failed.
@treturn[3] string Why: `"Timed out"`, or what went wrong with the connection, such as `"Connection reset"`.
]]
function Connection:receive(timeout)
    expect(1, timeout, "number", "nil")
    check_timeout(1, timeout)
    local timer = timeout and os.startTimer(timeout)
    while true do
        local ok, value = self.connection:take()
        if ok or value then
            if timer then os.cancelTimer(timer) end
            if ok then return value end
            if value == "closed" then return nil end
            return nil, value
        end

        local event, arg = os.pullEvent()
        if event == "timer" and arg == timer then return nil, "Timed out" end
    end
end

--- Close our side of the connection. Messages already sent are still delivered, and messages from the other side can
-- still be received until it closes too.
function Connection:close()
    self.connection:close()
end

--- Drop the connection at once, without delivering anything still waiting to be sent.
function Connection:abort()
    self.connection:abort()
end

--- Get the address and port of the other side.
--
-- @treturn string The address.
-- @treturn number The port.
function Connection:getPeer()
    return address.format(self.connection.remote_addr), self.connection.remote_port
end

--- Get the port of our side.
--
-- @treturn number The port.
function Connection:getPort()
    return self.connection.local_port
end

--- Get the connection's ID, which the `net_data`, `net_sent` and `net_closed` events carry.
--
-- @treturn number The ID.
function Connection:getId()
    return self.connection.id
end

--- Check whether the connection is open: messages can be sent, and the other side is there.
--
-- @treturn boolean Whether it's open.
function Connection:isOpen()
    local connection = self.connection
    return connection.state == "established" and not connection.closing
end

local Listener = {}
Listener.__index = Listener

--[[- Wait for a connection.

@tparam[opt] number timeout How long to wait, in seconds. Waits until one comes if not given.
@treturn[1] table The connection, with the same methods as one from `net.tcp.connect`.
@treturn[2] nil If none came in time, or the listener is closed.
@treturn[2] string Why not.
]]
function Listener:accept(timeout)
    expect(1, timeout, "number", "nil")
    check_timeout(1, timeout)
    local timer = timeout and os.startTimer(timeout)
    while true do
        local connection = self.listener:accept()
        if connection then
            if timer then os.cancelTimer(timer) end
            return setmetatable({ connection = connection }, Connection)
        end
        if self.listener.closed then return nil, "Listener is closed" end

        local event, arg = os.pullEvent()
        if event == "timer" and arg == timer then return nil, "Timed out" end
    end
end

--- Stop listening, freeing the port. Connections already accepted carry on.
function Listener:close()
    self.listener:close()
end

--- Get the port this listener is on.
--
-- @treturn number The port.
function Listener:getPort()
    return self.listener.port
end

--[[- Connections, which deliver messages in order and exactly once, much like TCP.

Messages lost on the way are sent again, and a sender waits when the receiver is behind. Connections stay open until
either side closes them, or until the other side stops answering, which is noticed within about two minutes (or two
more if the connection was idle).

The stack queues events for programs which wait for several things at once: `net_connection` (with the port) when a
listener has a connection to accept; `net_data` (with the connection's ID) when there's something new to receive;
`net_sent` (with the ID) when a connection can take more messages; and `net_closed` (with the ID and, if it failed,
why) when the connection has ended and everything has been received.

@usage A server which sends back whatever it's sent, and a client for it.

```lua
local listener = assert(net.tcp.listen(7))
while true do
    local connection = listener:accept()
    for message in connection.receive, connection do connection:send(message) end
    connection:close()
end
```

```lua
local connection = assert(net.tcp.connect("server.local", 7))
connection:send("Hello!")
print(connection:receive(5))
connection:close()
```
]]
tcp = {
    --[[- Connect to another computer.

    @tparam string target The name or address to connect to.
    @tparam number port The port to connect to.
    @tparam[opt=5] number timeout How long to wait for the other side to answer, in seconds.
    @treturn[1] table The connection, with `send`, `receive`, `close`, `abort`, `getPeer`, `getPort`, `getId` and
    `isOpen` methods.
    @treturn[2] nil If it couldn't connect.
    @treturn[2] string Why not, such as `"Connection refused"` (nothing is listening on that port) or `"Timed out"`.
    ]]
    connect = function(target, port, timeout)
        expect(1, target, "string")
        expect(2, port, "number")
        expect(3, timeout, "number", "nil")
        check_timeout(3, timeout)
        if not is_port(port) then return nil, PORT_ERROR end
        local s = load()

        local dst, err = resolve_number(target)
        if not dst then return nil, err end
        local connection
        connection, err = connections.connect(s, dst, port)
        if not connection then return nil, err end

        local timer = os.startTimer(timeout or CONNECT_TIMEOUT)
        local ok, result = pcall(function()
            while connection.state == "syn_sent" do
                local event, arg = os.pullEvent()
                -- The network runs after us for each event, so the answer which opened the connection may have come
                -- in with the event before this one. Only give up on a connection which is still opening.
                if event == "timer" and arg == timer and connection.state == "syn_sent" then return "Timed out" end
            end
        end)
        os.cancelTimer(timer)
        -- Give up on the connection if we stopped waiting (or were terminated).
        if not ok or result then connection:abort() end
        if not ok then error(result, 0) end
        if result then return nil, result end
        if connection.state ~= "established" then return nil, connection.error or "Connection failed" end
        return setmetatable({ connection = connection }, Connection)
    end,

    --[[- Listen for connections on a port. Close the listener once you're done, so the port is freed.

    @tparam number port The port.
    @treturn[1] table The listener, with `accept`, `close` and `getPort` methods.
    @treturn[2] nil If the port is in use.
    @treturn[2] string An error message.
    ]]
    listen = function(port)
        expect(1, port, "number")
        -- Load the network stack first: until then (as when a startup program listens), the TCP module isn't loaded.
        local network = load()
        local listener, err = connections.listen(network, port)
        if not listener then return nil, err end
        return setmetatable({ listener = listener }, Listener)
    end,
}

local to_hex, from_hex = files.hex.encode, files.hex.decode

local function require_crypto()
    if not crypto or not enclave then
        error("Secure connections need the crypto and enclave APIs, which are turned off on this server", 3)
    end
end

-- This computer's key for secure connections. It lives in the enclave, so it can't be copied.
local function identity()
    require_crypto()
    local public = enclave.publicKey("net.identity") or enclave.generate("net.identity", "x25519")
    return { public = public, exchange = function(peer) return enclave.exchange("net.identity", peer) end }
end

--[[- Get this computer's key for secure connections, which other computers see when it connects to them.

@treturn string The key, as 64 hexadecimal digits.
]]
function getIdentity()
    return to_hex(identity().public)
end

--[[- Get a short fingerprint of a key, for people to compare.

@tparam string key The key, as 64 hexadecimal digits.
@treturn string The fingerprint, such as `"3f9a 0c41 77d2 e810 5b6e"`.
@throws If the key isn't a key.
]]
function fingerprint(key)
    expect(1, key, "string")
    local bytes = #key == 64 and from_hex(key)
    if not bytes then error("bad argument #1 (expected a key: 64 hexadecimal digits)", 2) end
    require_crypto()
    return to_hex(crypto.sha256(bytes)):sub(1, 20):gsub("(....)", "%1 "):sub(1, -2)
end

--[[- Get the authorities this computer trusts to issue certificates (in `/.net/trust`).

@treturn { [string] = string } Each authority's key (as hexadecimal digits), and a description.
]]
function trusted()
    load()
    return trust_store.trusted()
end

--[[- Get the keys this computer has seen for other computers, when connecting securely (in `/.net/known_hosts`).

@treturn { [string] = string } Each name, and its key as hexadecimal digits. Entries which aren't a name and a key
(in a file which was changed by hand, say) are left out, as [`net.trusted`] does.
]]
function knownHosts()
    load()
    return trust_store.known_hosts()
end

--[[- Forget the key this computer has seen for a name, so the next secure connection to it learns a new one. Use this
when a computer's key changed for a good reason, such as the computer being replaced.

@tparam string name The name.
@treturn boolean Whether a key was forgotten.
]]
function forgetHost(name)
    expect(1, name, "string")
    load()
    return trust_store.forget_host(dns.normalise(name))
end

local SecureConnection = setmetatable({}, { __index = Connection })
SecureConnection.__index = SecureConnection

--[[- Send a message, encrypted. Any value [`cc.net.codec`] can encode works, up to about 60 KiB.

@param value The message.
@treturn[1] true If it was sent.
@treturn[2] nil If it couldn't be sent.
@treturn[2] string Why not.
]]
function SecureConnection:send(value)
    return self.session:send(value)
end

--[[- Wait for the next message.

@tparam[opt] number timeout How long to wait, in seconds.
@return[1] The message.
@treturn[2] nil If the other side has closed, and every message has been received.
@treturn[3] nil If nothing arrived in time, or the connection failed.
@treturn[3] string Why: `"Timed out"`, `"Message was tampered with"`, `"Connection closed unexpectedly"` (someone may
have cut it short), or what went wrong with the connection.
]]
function SecureConnection:receive(timeout)
    expect(1, timeout, "number", "nil")
    check_timeout(1, timeout)
    return self.session:receive(timeout)
end

--- Close our side of the connection, telling the other side we're done.
function SecureConnection:close()
    self.session:close()
end

--- Drop the connection at once.
function SecureConnection:abort()
    self.session:abort()
end

--- Get the other side's key.
--
-- @treturn string|nil The key, as 64 hexadecimal digits, or `nil` if it didn't say who it is.
function SecureConnection:getPeerKey()
    return self.session.peer_key and to_hex(self.session.peer_key)
end

--- Get the name the other side's certificate vouches for, if it had one this computer trusts.
--
-- @treturn string|nil The name.
function SecureConnection:getPeerName()
    return self.peer_name
end

--[[- Get how we know the other side is who it says it is.

@treturn string|nil `"certificate"` (a trusted authority vouches for it), `"pinned"` (its key was the one asked for),
`"known"` (it had the same key last time), `"new"` (it's the first connection to this name, so its key was learnt now),
or `nil` for the server's side of a connection.
]]
function SecureConnection:getTrust()
    return self.trust
end

local function wrap_session(connection, session, extra)
    local result = setmetatable({ connection = connection.connection, plain = connection, session = session }, SecureConnection)
    for k, v in pairs(extra or {}) do result[k] = v end
    return result
end

local SecureListener = {}
SecureListener.__index = SecureListener

--[[- Wait for a secure connection. Connections which fail their handshake are dropped, and waiting carries on.

While a client does its handshake, others wait: one which stalls holds them up for up to 10 seconds (5 for each
message from it which the handshake waits for).

@tparam[opt] number timeout How long to wait, in seconds. Waits until one comes if not given.
@treturn[1] table The connection, with the same methods as one from [`net.secure.connect`].
@treturn[2] nil If none came in time, or the listener is closed.
@treturn[2] string Why not.
]]
function SecureListener:accept(timeout)
    expect(1, timeout, "number", "nil")
    check_timeout(1, timeout)
    local deadline = timeout and os.clock() + timeout
    while true do
        local remaining = deadline and math.max(0, deadline - os.clock())
        local connection, err = self.listener:accept(remaining)
        if not connection then return nil, err end

        local session, handshake_err = secure_connections.server(connection, {
            crypto = crypto, static = self.identity, certificate = self.certificate, timeout = HANDSHAKE_TIMEOUT,
            anonymous = self.anonymous,
        })
        if session then return wrap_session(connection, session) end
        log_error(("Secure connection from %s failed: %s"):format(connection:getPeer(), handshake_err))
    end
end

--- Stop listening, freeing the port.
function SecureListener:close()
    self.listener:close()
end

--- Get the port this listener is on.
--
-- @treturn number The port.
function SecureListener:getPort()
    return self.listener:getPort()
end

--[[- Secure connections: like [`net.tcp`], but encrypted, and both sides know who they're talking to.

Each computer has a key, kept in its enclave so it can't be copied. When a client connects, it checks the server is who
it should be, in this order:

 1. If the client gave the server's key (`options.key`), it must match.
 2. If the server has a certificate from an authority the client trusts (see the `netkeys` program), it must be for
    the name the client asked for.
 3. Otherwise the client remembers the server's key the first time it connects to a name (in `/.net/known_hosts`), and
    refuses to connect if the key is ever different, as SSH does. Someone pretending to be the server on the very first
    connection would go unnoticed, so check the fingerprint (`getPeerKey` and [`net.fingerprint`]) when it matters.

The server learns the client's key too, which it can check against a list of keys it allows.

Messages are encrypted and authenticated: anything changed, replayed or cut short on the way is noticed, and ends the
connection. They may hold the same values as any connection's.

@usage Connect to a server, and print its key's fingerprint.

```lua
local connection = assert(net.secure.connect("bank.spawn", 443))
print(net.fingerprint(connection:getPeerKey()))
```
]]
secure = {
    --[[- Connect securely to another computer.

    @tparam string target The name or address to connect to.
    @tparam number port The port to connect to.
    @tparam[opt] {
        timeout? = number, key? = string, trust? = string, anonymous? = boolean,
    } options How long to wait for each step, in seconds (5 by default); the server's key, as hexadecimal digits, if
    it's known; `"certificate"` to only accept a server with a trusted certificate; and whether to connect without
    saying who we are (which needs the server's key, given or known).
    @treturn[1] table The connection, with the same methods as one from `net.tcp.connect`, and `getPeerKey`,
    `getPeerName` and `getTrust`.
    @treturn[2] nil If it couldn't connect.
    @treturn[2] string Why not.
    ]]
    connect = function(target, port, options)
        expect(1, target, "string")
        expect(2, port, "number")
        expect(3, options, "table", "nil")
        options = options or {}
        local timeout = options.timeout
        if timeout ~= nil and (type(timeout) ~= "number" or not (timeout >= 0 and timeout < math.huge)) then
            error("bad option timeout (invalid timeout)", 2)
        end
        if options.trust ~= nil and options.trust ~= "certificate" then
            error("bad option trust (expected \"certificate\" or nothing)", 2)
        end
        if not is_port(port) then return nil, PORT_ERROR end
        require_crypto()
        load()

        local name = dns.normalise(target)
        local pinned = options.key and from_hex(options.key)
        if options.key and (not pinned or #pinned ~= 32) then error("bad option key (expected 64 hexadecimal digits)", 2) end
        local remote_static
        if options.anonymous then
            remote_static = pinned or trust_store.known_key(name)
            if not remote_static or #remote_static ~= 32 then return nil, "Connecting anonymously needs the server's key" end
        end

        local connection, err = tcp.connect(target, port, options.timeout)
        if not connection then return nil, err end

        local trust, peer_name
        local function verify(key, info)
            if pinned then
                if not crypto.equals(key, pinned) then return nil, "The server's key isn't the one given" end
                trust = "pinned"
                return true
            end

            local problem = "has no certificate"
            local certificate = info.certificate and certificates.decode(info.certificate)
            if certificate then
                local ok, reason = certificates.verify(crypto, certificate, {
                    name = name, key = key, now = os.epoch("utc"), trusted = (function()
                        local result = {}
                        for authority in pairs(trust_store.trusted()) do result[from_hex(authority)] = true end
                        return result
                    end)(),
                })
                if ok then
                    trust, peer_name = "certificate", certificate.name
                    return true
                end
                problem = reason
            end
            if options.trust == "certificate" then return nil, "The server's certificate " .. problem end

            trust = trust_store.check_host(name, key)
            if not trust then
                return nil, ("The key for %s has changed! Something may be pretending to be it. If you know why it " ..
                    "changed, forget the old key with 'netkeys forget %s'."):format(name, name)
            end
            return true
        end

        local session
        session, err = secure_connections.client(connection, {
            crypto = crypto, static = not options.anonymous and identity() or nil,
            pattern = options.anonymous and "NK" or "XX", remote_static = remote_static,
            timeout = options.timeout or HANDSHAKE_TIMEOUT, verify = verify,
        })
        if not session then return nil, err end
        return wrap_session(connection, session, { trust = trust or "pinned", peer_name = peer_name })
    end,

    --[[- Listen for secure connections on a port.

    @tparam number port The port.
    @tparam[opt] { anonymous? = boolean } options Whether to accept clients which don't say who they are.
    @treturn[1] table The listener, with `accept`, `close` and `getPort` methods.
    @treturn[2] nil If the port is in use.
    @treturn[2] string An error message.
    ]]
    listen = function(port, options)
        expect(1, port, "number")
        expect(2, options, "table", "nil")
        require_crypto()
        local own = identity()
        local listener, err = tcp.listen(port)
        if not listener then return nil, err end

        -- Offer our certificate, if we have one.
        local certificate = trust_store.certificate()
        return setmetatable({
            listener = listener, identity = own, certificate = certificate, anonymous = options and options.anonymous,
        }, SecureListener)
    end,
}

-- Cellular networks: a phone, a cell and a network's core, which run in the background process, and the files they
-- keep. They're in `cc.internal.net.cell.api`, made once the network stack is loaded; `net.cell` hands its work to it.
function make_cellular()
    return env_require("cc.internal.net.cell.api").new {
        stack = stack, load = load, log_error = log_error, require_crypto = require_crypto, getIdentity = getIdentity,
        fingerprint = fingerprint, secure = secure, check_timeout = check_timeout,
    }
end

-- The functions `net.cell` hands its work to, once the stack is loaded.
local function cellular()
    load()
    return cellular_api.api
end

--[[- Cellular networks: pocket computers as phones, which keep their address and connections while moving between cells.

A phone needs a SIM, activated on a network with a code from its administrator (`cell activate`, or
`net.cell.activate`). Then it finds the strongest cell of its network, attaches, and gets an address, with a default route through the cell.
It moves between cells by itself. Phones can send each other messages by number, which the network keeps until the phone
they're for is reachable.

Cells run `celld`, and the network's core runs `cellcore`. Both run in the stack's background process, so the computer
can be used for other things, and start again when it does.

The stack queues `cell_state` (with the phone's state) when it attaches or loses service, `cell_message` (with the
sender's number and the text) when a message arrives, `cell_sent` (with a message's ID, whether the network took it,
and why not) for each message sent, and `cell_messages` whenever the messages it keeps change in another way: one was
read or deleted, say.
]]
cell = {
    --[[- Get the phone's state.

    @treturn table `state` (`"none"` with no SIM, `"off"` when cell service is turned off, `"inactive"` (no SIM, but
    listening for cells), `"activating"`, `"searching"`, `"attaching"`, `"attached"` or `"rejected"`); `network`, the
    SIM's own; `subscriber` (`id` and
    `number`, and `full`, the number other networks' phones reach it at, once it has attached, if its network has a
    number prefix; and `dns`, the DNS `servers` and `domain` its network gives it, if any); `cell`, the cell it's using; `address`; `cells`, the cells it may use which it hears, strongest first, each
    with `id` and `signal`; `networks`, the names of the networks around; why it was rejected or activation failed
    (`rejected`, `activation_error`);

     - `enabled`: whether cell service is turned on (see `net.cell.setEnabled`): without a SIM, whether the phone
       listens for cells;
     - `signal` and `serving_network`: the signal strength (dBm) and network of the cell it's using, when attached;
     - `fading`: whether that cell has gone quiet for now (behind a hill, say). The phone holds its packets, and waits
       for the cell to come back, or carries on through another cell of its network without attaching again: it only
       counts as having lost service (and searches) if neither happens for a while. Show no bars meanwhile.
     - `messages_only`: whether that cell only carries messages (a satellite, say), so there's no route for packets;
     - `sent_age` and `received_age`: how long ago, in seconds, the phone last sent and received a packet (not what it
       and its cell say to each other, nor messages), if it has;
     - `sensitivity`: the weakest signal (dBm) the computer's radio modem hears, if it has one: a pocket computer's or
       a turtle's needs a stronger signal than a placed computer's. The bars are drawn from it, one for each 10 dB:
       four from 30 dB above it;
     - `roaming`: whether that's another network than the SIM's own (and not one it treats as its own);
     - `partners` and `equivalent`: the networks the SIM's own has agreements with, as sets of names, and those of them
       the phone treats as its own network (it isn't roaming there);
     - `selection`: `"auto"`, or the only network it has been told to use (see `net.cell.setNetwork`);
     - `bands` and `pinned`: the only bands it may use, by name, and the ID of the only cell, if it was told (see
       `net.cell.setBands` and `net.cell.pinCell`);
     - `two_links`: whether the phone may use two cells at once while it's on the move (see `net.cell.setTwoLinks`), and
       `second`: the cell it uses now as well as `cell`, if it does;
     - `auto_time_zone`: whether the phone sets the computer's time zone from its network's (see
       `net.cell.setAutoTimeZone`), and `network_time_zone`: the time zone its network says through the cell it uses,
       in hours ahead of UTC (as [`os.setTimeZone`] takes it), if it says one;
     - `newer`: whether it heard a cell (or core) lately which speaks a newer version of the network than it does,
       which may be why a phone which is searching finds no cell it can use;
     - `unread`: how many messages haven't been read;

     - `heard`: every cell it has heard in the last 30 seconds, of any network, the ones heard in the last few seconds
       first, then strongest first. Each has `id`, `network`, `signal` (dBm), `area`, `load` (0 to 1), `age` (seconds
       since it was last heard), `band` (such as `"b20"`), `interval` (how often it sends system information, in
       seconds), `pos` (where it says it is, as `{ x, y, z }`, if it does) and `distance` (how far away it was, in
       blocks, if it says where it is), `service` (`"sms"` if it only carries messages), `name` (its cell site's
       name, up to 8 characters, if it says one: anyone can say any, so a cell of another network's may be anything),
       `serving` (whether the
       phone uses it), `second` (whether it's the second cell the phone uses, as well as that one), and `verified`: for cells of the phone's
       own network, whether their system information came from the operator (`false` may mean a fake cell), or `nil`
       for other networks;
     - `strongest`: the strongest cell heard lately, of any network, as `heard` has it (the first of those heard lately
       enough to use), if there is one: without a SIM, the status bar shows its signal;
     - `events`: the last 20 things which happened, oldest first. Each has `kind` and `time` (as `os.epoch("utc")`
       gives it): `"activated"` (with `network`), `"activation_failed"` (`reason`), `"attached"` (`cell`),
       `"handover"` (`from` and `to`), `"home"` (back to its own network, `from`), `"service"` (off a cell which only
       carries messages, `from`), `"lost"` (`cell`) or `"rejected"` (`reason`).

    A computer without a SIM only hears cells once it listens: from when it starts, once cell service is turned on
    (see `net.cell.setEnabled`), or until it restarts, with `net.cell.listen` (or while it activates).
    ]]
    info = function()
        return cellular().info()
    end,

    --[[- Listen for cells, so `net.cell.info` lists them (`heard`) and the networks around, on a computer which isn't
    activated yet, until it restarts. A phone which is activated (or turned on without a SIM) listens already: it then
    listens on every carrier for a few seconds, as it otherwise only listens on those it heard lately. This is for the
    `cell` program's monitor.

    @treturn[1] true If it's listening.
    @treturn[2] nil If it can't.
    @treturn[2] string Why not.
    ]]
    listen = function()
        return cellular().listen()
    end,

    --[[- Work out where this computer is, from the cells around which say where they are (see `celld`), and how far
    away each is, as GPS does with its hosts. Cells of the phone's own network (and partners') are used if they're
    enough: their system information is signed, so it can be trusted. Otherwise any which say where they are, which
    anyone could fake.

    The phone hears each cell every few seconds, at its own time. A phone which stays put is found exactly. One which
    moves heard each cell from somewhere else, so from the last few seconds' distances it works out how it's moving as
    well as where it is: exactly, if it goes steadily in a straight line. The error allows for a turn too recent for
    the distances to show (a few blocks at walking pace), and for how badly they fit after an earlier one.
    Cells far apart from each other, and at different heights, give the best positions; cells all at one height can't
    say which side of them the phone is.

    @treturn[1] number This computer's `x` position.
    @treturn[1] number Its `y` position.
    @treturn[1] number Its `z` position.
    @treturn[1] number How far off that may be, in blocks: 0 if it's exact.
    @treturn[2] nil If it can't tell.
    @treturn[2] string Why not.
    ]]
    locate = function()
        return cellular().locate()
    end,

    --[[- What `net.cell.locate` works from: each cell heard lately which says where it is, and how far away it was,
    each time the phone measured that over the last ten seconds. [`gps.locate`] adds these to what its hosts say, if
    asked to. Programs can work with them too: to draw the cells on a map, say, or to tell how far the nearest is.

    @treturn[1] { { id = number, x = number, y = number, z = number, distance = number, age = number, verified = boolean }... }
    The fixes: the cell's ID, where it says it is, how far away it was, how many seconds ago that was, and whether
    its system information checked out (the phone's own network's does, and its partners'), which anyone else's
    could be made up.
    @treturn[2] nil If this computer isn't listening for cells.
    @treturn[2] string Why not.
    ]]
    fixes = function()
        return cellular().fixes()
    end,

    --[[- Activate this computer's SIM on a network, with a code from the network's administrator. Activating again, with
    a new code, moves a subscription to this computer.

    A phone which has been listening for a while only listens on the carriers it heard lately, so it may not hear the
    network yet: it then listens on every carrier for a few seconds, and says there's no cell of it in range. Ask again
    then, as the `cell` program does.

    @tparam string network The network's name, as `net.cell.info().networks` lists them. Spaces at its ends don't count.
    @tparam string code The activation code, such as `"7Q2M-K4XD-9PRB-T6WN-HJ3C"`.
    @treturn[1] true If activation started. `cell_state` events say how it goes: `"searching"` once it worked.
    @treturn[2] nil If it couldn't start.
    @treturn[2] string Why not.
    ]]
    activate = function(network, code)
        expect(1, network, "string")
        expect(2, code, "string")
        return cellular().activate(network, code)
    end,

    --[[- Send a message to another phone by its number. A phone of another network which exchanges messages with this
    one has a number such as `6660042`: that network's number prefix, followed by its number there. If that network's
    core can't be reached, the network keeps the message, says it has it, and sends it on once it can (and if it isn't
    delivered after all, a message from the network says so). A number with no prefix the network knows isn't
    reachable.

    The phone sends it until the network says it has it, so a lost radio frame doesn't lose the message. A `cell_sent`
    event says how that went: the message's ID and `true`, or `false` and why not (nobody has that number, say). The
    network then keeps it until the phone it's for is reachable.

    Without service (or while cell service is off), the message waits, even if the computer restarts, and is sent once
    the phone has service.

    @tparam string number The number.
    @tparam string text The message, up to 1000 characters.
    @treturn[1] true If it's being sent, or waits to be. It's listed by `net.cell.messages`, with how it's getting on.
    @treturn[1] number The message's ID, which the `cell_sent` event has.
    @treturn[2] nil If it couldn't be sent.
    @treturn[2] string Why not.
    ]]
    send = function(number, text)
        expect(1, number, "string")
        expect(2, text, "string")
        return cellular().send(number, text)
    end,

    --[[- Get the messages this phone has received and sent, oldest first (the last 100).

    @treturn { { n = number, from? = string, to? = string, text = string, time = number, read? = boolean,
    status? = string, error? = string }... } The messages. Each has `n`, a number which stays the same as other messages
    come and go; `text`; and `time` (as `os.epoch("utc")` gives it). Received messages have `from`, the sender's number,
    and `read`. Sent messages have `to`, and `status`: `"waiting"` (there's no service, or cell service is off: it's
    sent once there is), `"sending"`, `"sent"` (the network has it) or `"failed"`, with `error` saying why.
    ]]
    messages = function()
        return cellular().messages()
    end,

    --[[- Mark messages as read.

    @tparam[opt] number n The message's number, as `net.cell.messages` gives it. Without one, every message is marked.
    @treturn number How many messages were marked.
    ]]
    markRead = function(n)
        expect(1, n, "number", "nil")
        return cellular().markRead(n)
    end,

    --[[- Delete a message.

    @tparam number n The message's number, as `net.cell.messages` gives it.
    @treturn boolean Whether there was such a message.
    ]]
    deleteMessage = function(n)
        expect(1, n, "number")
        return cellular().deleteMessage(n)
    end,

    --[[- Turn cell service off or on. While it's off, the phone doesn't listen or send, has no address, and isn't
    started with the computer. The SIM and messages are kept.

    Without a SIM, it's off until turned on. Then the phone only listens for cells, from when the computer starts too:
    the status bar says there's no SIM, with the strongest cell's signal, `net.cell.info` lists the cells and networks
    around, and `net.cell.locate` says where the computer is. That's kept even without a modem: the phone starts once
    one comes, as with a SIM.

    @tparam boolean enabled Whether cell service should be on.
    @treturn[1] true If it's now as asked.
    @treturn[2] nil If it couldn't be turned on.
    @treturn[2] string Why not.
    ]]
    setEnabled = function(enabled)
        expect(1, enabled, "boolean")
        return cellular().setEnabled(enabled)
    end,

    --[[- List the networks around, and the SIM's own.

    @treturn { { name = string, kind = string, allowed = boolean, signal? = number, serving = boolean,
    selected = boolean, equivalent? = boolean }... } Each network's `name`; its `kind`: `"home"` (the SIM's own, or one
    the phone treats as its own, which is `equivalent`), `"partner"` (one the SIM's network has a roaming agreement
    with) or `"other"`; whether the phone knows it's `allowed` to use it (its own
    network or a partner: it can still be told to use another, which it tries); the `signal` of its
    strongest cell in range (dBm), or `nil` if none is; whether the phone is using it now (`serving`); and whether it's
    the network the phone has been told to use (`selected`). The SIM's own network comes first, then those it treats as
    its own, then partners, then the rest, strongest first.
    ]]
    networks = function()
        return cellular().networks()
    end,

    --[[- Choose the network to use, or let the phone choose.

    Left to itself, the phone uses its SIM's own network when it can hear it (or one it treats as its own), and
    otherwise a partner's: it stays on its own network until it loses it, and goes back once its own network is stronger
    than the one it roams on. Where
    it hears neither, it tries other networks too, which may have an agreement with its own it hasn't heard of yet.
    Told to use one network, it uses no other, and has no service where that network has no cells. That may be any
    network: one the phone doesn't know has an agreement with its own, it tries anyway (and keeps trying, if turned
    away), and learns that it's a partner if it is.

    @tparam[opt] string name The network's name, or `nil` (or `"auto"`) to let the phone choose. Spaces at its ends
    don't count.
    @treturn[1] true If the choice was made.
    @treturn[2] nil If it couldn't be.
    @treturn[2] string Why not.
    ]]
    setNetwork = function(name)
        expect(1, name, "string", "nil")
        return cellular().setNetwork(name)
    end,

    --[[- Say which cellular bands the phone may use, or let it use any.

    Left to itself, a phone uses whichever band's cell suits it best: the highest band which is strong enough, and
    otherwise the strongest cell. Told which bands it may use, it uses (and listens on) no other, and has no service
    where its networks have no cell on them.

    @tparam[opt] { string... } bands The bands' names, such as `{ "b20", "b3" }`, or `nil` for any band.
    @treturn[1] true If the choice was made.
    @treturn[2] nil If it couldn't be.
    @treturn[2] string Why not.
    ]]
    setBands = function(list)
        expect(1, list, "table", "nil")
        return cellular().setBands(list)
    end,

    --[[- Pin the phone to one cell, or let it choose again.

    A phone chooses its cell by itself, and moves between cells as it's carried around. Pinned to a cell, it uses no
    other, whatever else it hears: and has no service where it can't hear that cell. This is for a phone which stays
    where it is and should use a cell the phone wouldn't choose by itself: a relay's, say, whose cell reaches the core
    through its phone, and should do so through a cell with a good link of its own.

    @tparam[opt] number cell The cell's ID, as `net.cell.info` lists it (`heard`), or `nil` to let the phone choose.
    @treturn[1] true If the choice was made.
    @treturn[2] nil If it couldn't be.
    @treturn[2] string Why not.
    ]]
    pinCell = function(cell)
        expect(1, cell, "number", "nil")
        return cellular().pinCell(cell)
    end,

    --[[- Set the power the phone sends with, or let it send with its default: 23dBm, as much as a pocket computer may.

    A cell hears a phone only as far as the phone's power reaches, however strong the cell is. Cells send with 30dBm
    unless they're told otherwise, as they hear 7dB better than pocket computers and turtles do: so a phone sending with
    23dBm reaches a cell from as far away as it hears it. Power belongs to the modem, so all the computer's messages
    on it are sent with it while the phone runs. A computer which is a cell as well (a relay) sends with its cell's power.

    @tparam[opt] number power The power, in dBm, within what this computer's modem may send with (see
    `net.cell.transmitPower`); or `nil` for the default.
    @treturn[1] true If it was set.
    @treturn[2] nil If it couldn't be.
    @treturn[2] string Why not.
    ]]
    setPower = function(power)
        expect(1, power, "number", "nil")
        return cellular().setPower(power)
    end,

    --[[- Get the power the phone sends with, and what it may be set to.

    @treturn table The power it was set to (`power`, or `nil` for the default), the `default`, what this computer is
    (`device`: `"computer"`, `"pocket computer"` or `"turtle"`), and, if it has a radio modem, its `kind`
    (`"wireless"` or `"ender"`: an ender modem radiates less than it's set to), the power it sends with `now`, and the
    `least` and `most` it may be set to, in dBm. If this computer runs a cell, `cell` is the power the cell sends with,
    which its phone sends with too.
    ]]
    transmitPower = function()
        return cellular().transmitPower()
    end,

    --[[- Say whether the phone may use two cells at once while it's on the move, as it does unless it's told not to.

    A phone which moves fast may lose its cell in a moment. With two links, it uses a second cell as well as its own, at
    another place if it can: each packet goes through both, and its network sends each through both, so losing one costs
    nothing while it looks for another. Whoever gets a packet twice drops one. This sends everything twice over the air,
    so it may be turned off on a busy server. With one link, the phone still notices that its cell is gone within a second,
    and moves to another at once.

    It's only used on the move (the phone knows from how far away its cells are) and on the phone's own network, where
    its core and cells run a version which can. A computer which runs a cell as well (a relay) never uses two. This is kept,
    from when the computer starts too.

    `net.cell.info` says whether it's on (`two_links`), and the second cell while there is one (`second`).

    @tparam boolean enabled Whether it may use two. Turned off, it stops using the second at once.
    @treturn true Once it's set.
    ]]
    setTwoLinks = function(enabled)
        expect(1, enabled, "boolean")
        return cellular().setTwoLinks(enabled)
    end,

    --[[- Say whether the phone sets the computer's time zone (see [`os.setTimeZone`]) from its network's, as it does
    unless it's told not to.

    A network may say its time zone, which its cells send with their system information (`cellcore timezone`). A
    phone which sets its time zone automatically takes it each time it attaches, or moves to another cell where its
    network says one, and whenever the network says another: [`os.time`] then says the time there. Where the network
    says none, the time zone stays as it was. Told not to, the phone leaves the time zone as it's set, by hand or with
    [`os.setTimeZone`]. This is kept, from when the computer starts too.

    `net.cell.info` says whether it's on (`auto_time_zone`), and the network's time zone (`network_time_zone`).

    @tparam boolean enabled Whether to set it automatically. Turned on, the phone takes its network's at once, if
    it says one.
    @treturn true Once it's set.
    ]]
    setAutoTimeZone = function(enabled)
        expect(1, enabled, "boolean")
        return cellular().setAutoTimeZone(enabled)
    end,

    --[[- Run a cell of a cellular network on this computer, in the background, from now on (also when the computer
    starts). It connects to the network's core, and if the core hasn't allowed this computer yet, waits until it does.
    This is for the `celld` program.

    A cell may serve several networks, which share it: give it each network's core. It connects to each, and serves
    each network while its core is there, naming each in its system information. Phones of each choose it as a cell of
    their network (or of one they roam on), and it takes them to that network's core.

    The cell is on a carrier (5MHz of a cellular band), which its first core picks: in the band it asks for, if it
    does. It sends its system information as often as its core says, unless it's told otherwise. A core's network may
    have no carrier for it (a new network has none, until its administrator chooses some): the cell then waits, off the
    air, until it has. With `override`, the cell may be put on carriers its cores' networks don't have.

    Given no core, it starts as it's set up: with the cores and settings it had, and every change made since with
    `net.cell.configureCell`. Given cores, they and the settings replace everything it had.

    @tparam[opt] string|{ string... } core The core's name or address, or those of several networks' cores.
    @tparam[opt] number|{ area? = number, band? = string|{ string... }, interval? = number, name? = string,
    pos? = { number, number, number }, power? = number, service? = string, override? = boolean } settings The cell's
    tracking area; or that,
    the cellular band it should be on (such as `"b20"`; or a list of bands and carriers, such as `{ "b20", "b3/2" }`, for
    a cell on each: a cell site with several bands, which is a cell of its own on each to phones), how often it sends system information, in seconds,
    the site's name (1 to 8 printable characters, such as `"HILL-1"`, which its cells say in their system information,
    and phones' cell monitors show), where it is (its computer's block position,
    which it says in its system information, so phones can work out where they are), the power its modem sends with, in
    dBm (30 if not said: as far as phones, sending with 23, can answer), `"sms"` for a cell which only carries messages, such as a satellite: phones use it only when no cell which
    carries everything will do, and have no route for packets while they do; and whether it may be on carriers its
    networks don't offer (`override`).
    @treturn[1] true If it started.
    @treturn[2] nil If it couldn't.
    @treturn[2] string Why not.
    ]]
    startCell = function(core, settings)
        expect(1, core, "string", "table", "nil")
        expect(2, settings, "number", "table", "nil")
        if type(settings) == "table" then
            for key, kind in pairs {
                area = "number", band = "string", interval = "number", name = "string", pos = "table", power = "number",
                service = "string", override = "boolean",
            } do
                local value = settings[key]
                -- Several bands (or carriers) come as a list.
                if value ~= nil and type(value) ~= kind and not (key == "band" and type(value) == "table") then
                    error(("bad field '%s' (%s expected, got %s)"):format(key, kind, type(value)), 2)
                end
            end
        end
        return cellular().startCell(core, settings)
    end,

    --[[- Change this computer's cell: the cores it connects to, or one of its settings, keeping everything else as it
    was. Everything is checked before anything changes, so a value which won't do changes nothing.

    While the cell runs, most changes are made at once, and its phones keep their service: a core added is connected
    to, and one removed (with its network) no longer served, while the other networks carry on; and where the cell
    says it is, whether it only carries messages, its site's name, how often it sends system information and its power
    change on the air. The area, and bands (or carriers) other than those it's on, are said to its cores only as it connects: so for
    them it starts again, and its phones lose service for a moment. It won't go to a band none of the networks it serves
    has a carrier in, unless it may override what they offer (`override`): its cores then put it on the carriers it
    names, theirs or not. A cell left with no cores stops.

    The cell doesn't start for this: that's `net.cell.startCell`.

    A cell which gets its first core here stands by at first: it connects to the core, which must allow it, and learns
    which carriers the network has, but sends nothing on the air until its bands are confirmed. Saying which bands it
    should use (or that any will do, with `false`) confirms them, and so does `confirmed`.

    @tparam { cores? = { string... }, area? = number|boolean, band? = string|{ string... }|boolean, interval? = number|boolean,
    name? = string|boolean, pos? = { number, number, number }|boolean, power? = number|boolean, service? = string|boolean,
    override? = boolean, confirmed? = boolean } changes What to
    change, as `net.cell.startCell` takes it, and `cores`, every core it should connect to. `false` puts a setting back
    as it is when it's not set: area 0, any band, as often as its cores say, no name, not saying where it is, 30dBm,
    and carrying everything. `confirmed = true` confirms the cell's bands as they're set, and `override` says whether
    it may be on carriers its networks don't offer.
    @treturn[1] true If it changed.
    @treturn[1] boolean Whether the cell started again for it.
    @treturn[2] nil If it couldn't.
    @treturn[2] string Why not.
    @usage Say where the cell is, keeping its cores and other settings.

    ```lua
    net.cell.configureCell({ pos = { 120, 70, -340 } })
    ```
    ]]
    configureCell = function(changes)
        expect(1, changes, "table")
        if changes.cores ~= nil then
            if type(changes.cores) ~= "table" then
                error(("bad field 'cores' (table expected, got %s)"):format(type(changes.cores)), 2)
            end
            for i, core in ipairs(changes.cores) do
                if type(core) ~= "string" then
                    error(("bad field 'cores' (core %d is a %s, not a string)"):format(i, type(core)), 2)
                end
            end
        end
        for key, kind in pairs {
            area = "number", band = "string", interval = "number", name = "string", pos = "table", power = "number",
            service = "string",
        } do
            local value = changes[key]
            if value == true or value ~= nil and value ~= false and type(value) ~= kind
                and not (key == "band" and type(value) == "table") then
                error(("bad field '%s' (%s or false expected, got %s)"):format(key, kind, type(value)), 2)
            end
        end
        if changes.override ~= nil and type(changes.override) ~= "boolean" then
            error(("bad field 'override' (boolean expected, got %s)"):format(type(changes.override)), 2)
        end
        return cellular().configureCell(changes)
    end,

    --- Stop this computer's cell, and don't start it when the computer starts.
    stopCell = function()
        return cellular().stopCell()
    end,

    --[[- Get the state of this computer's cell.

    @treturn table Its `state`: `"stopped"`, `"connecting"`, `"waiting"` (for the core to allow it), `"standby"` (let
    in, but off the air until its bands are confirmed: `confirmed` is then false), `"unplaced"` (its cores' networks
    have no carrier for what it's set to be on, and it waits, off the air, until one has), `"serving"`,
    `"lost"` (it couldn't reach the core, or lost it, and tries again in `retry` seconds) or `"refused"`; `error`, saying
    why; the `core`; the `network` it serves; its `id` and `fingerprint`, which the core's administrator checks before
    allowing it; every core it connects to (`cores`, or `nil` if it has none); whether it starts with the computer
    (`enabled`: false once it was stopped); its settings, if they were set: `area` (0 if not), `band`, `interval`, the
    site's `name`, where it
    says it is (`pos`, as `{ x, y, z }`), the power it sends with (`power`, in dBm, if it was set: otherwise `default_power`), `service` (`"sms"` if it only
    carries messages) and `override` (whether it may be on carriers its networks don't offer); while it's on the air, how often it sends system information now (`current_interval`, in
    seconds), the `carrier` it's on and its `ul` channel there, and `cells`, the same (with its `id`) for each cell the
    computer runs, when it's set to have cells on several bands or carriers (the first is the one `carrier` and `ul` are
    of, and has the computer's ID); and, while it runs, `links`: the same (`core`, `state`, `error`, `retry` and
    `network`) for each core, with `carriers`, those its network has, by name, and `unplaced`, what the cell is set to
    be on which that core's network has no carrier for. Then the cell's own state is the best of its cores'.
    ]]
    cellInfo = function()
        return cellular().cellInfo()
    end,

    --[[- Run this computer's cellular core, in the background, from now on (also when the computer starts). Set it up
    first, with `cellcore setup`. The `cellcore` program manages it while it runs, over the control port. This is for
    the `cellcore` program.

    The operator's keys live in the enclave: `cell.operator` (X25519) and `cell.signing` (Ed25519). This computer
    forwards packets, as phones' packets go through it.

    @treturn[1] true If it started, or was running already.
    @treturn[2] nil If it couldn't start.
    @treturn[2] string Why not.
    ]]
    startCore = function()
        return cellular().startCore()
    end,

    --[[- Say whether this computer is a cellular network's core, and whether the core is running. The `cellcore`
    program says more, from the core itself.

    @treturn table|nil `network`, the network's name; `running`, whether the core is running now; and `enabled`,
    whether it starts with the computer. Nil if this computer isn't set up as a core.
    ]]
    coreInfo = function()
        return cellular().coreInfo()
    end,

    --[[- Manage a cellular network's core: this computer's, or (over the network) another's.

    The core must know the computer managing it. Its own computer always may. Any other waits the first time, until
    someone allows its key on the core (`cellcore allow <ID>`, after checking the fingerprint is this computer's), and
    is let straight in from then on. The connection is a secure one (see [`net.secure`]), to port 2123.

    @tparam[opt] string core The core's name or address. Without one, this computer's own core.
    @tparam[opt] function(fingerprint:string):boolean|nil waiting Called if the core hasn't allowed this computer yet,
    with this computer's fingerprint, to show whoever can allow it. Unless it returns `false`, this function then waits
    until the core allows this computer, refuses it, or gives up (after ten minutes). Without it, there's no waiting.
    @treturn[1] table The manager, with a method for each thing a core can be asked (`status`, `log`, `add`, `remove`,
    `set`, `allow`, `deny`, `carry`, `uncarry`, `rename`, `beacon`, `timeZone`, `dns`, `hostnames`, `stop`,
    `restart`), `request` for anything else, and `close`.
    Its `network` field is the network's name.
    @treturn[2] nil If the core can't be managed from here.
    @treturn[2] string Why not.
    @treturn[2] string|nil This computer's fingerprint, if it's because the core hasn't allowed it.
    @usage List a network's subscribers from another computer.

    ```lua
    local core = assert(net.cell.manage("10.64.0.1"))
    for _, subscriber in ipairs(assert(core:status()).subscribers) do print(subscriber.id, subscriber.number) end
    core:close()
    ```
    ]]
    manage = function(core, waiting)
        expect(1, core, "string", "nil")
        expect(2, waiting, "function", "nil")
        return cellular().manage(core, waiting)
    end,

    --- Stop this computer's cellular core, and don't start it when the computer starts.
    stopCore = function()
        return cellular().stopCore()
    end,
}

--[[- Read and write bytes over a connection, like a file. Writes are collected and sent in chunks of 16 KiB, so call
`flush` (or `close`) to send the last of them.

Both sides must use streams: a stream only carries text, and is confused by other messages.

@tparam table connection A connection from `net.tcp.connect`, or a listener's `accept`.
@treturn table The stream, with `read`, `readLine`, `readAll`, `write`, `writeLine`, `flush` and `close` methods. Reading
returns `nil` once the other side has closed, and errors if the connection fails.
@usage Send a file.

```lua
local connection = assert(net.tcp.connect("server.local", 115))
local stream = net.stream(connection)
local file = fs.open("data.txt", "rb")
stream.write(file.readAll())
file.close()
stream.close()
```
]]
function stream(connection)
    expect(1, connection, "table")
    local kind = getmetatable(connection)
    if kind ~= Connection and kind ~= SecureConnection then error("bad argument #1 (expected a connection)", 2) end
    return streams.wrap(connection)
end

--[[- Get the most recent errors in the network stack, for debugging. Errors are kept here rather than printed, so they
don't interrupt other programs.

@treturn { string... } Up to 16 error messages, oldest first.
]]
function getErrors()
    local result = {}
    for i, err in ipairs(errors) do result[i] = err end
    return result
end

--[[- Start or stop capturing frames, for debugging. While capturing, a `net_frame` event is queued for every frame
sent or received. Capturing stops by itself after 30 seconds unless renewed, in case the program using it stops.

The event has the direction (`"in"` or `"out"`), the interface's name, the frame, and for incoming radio frames the
signal strength.

@tparam boolean enabled Whether to capture frames.
]]
function capture(enabled)
    expect(1, enabled, "boolean")
    load():set_capture(enabled)
end
