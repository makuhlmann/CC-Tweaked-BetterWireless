-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[- A cell: a tower which phones attach through, relaying between them and the core.

> [!DANGER]
> This is an internal module and SHOULD NOT be used in your own code. Use the `celld` program instead.

A cell broadcasts signed system information every few seconds (the same signed bytes each time, until something in it
changes or they're ten seconds old, so phones needn't check them again), relays phones' attach handshakes to the core,
and carries their packets: sealed with the key it shares with each phone over the radio, and sealed tunnels to the
gateway behind it. When a phone reports a stronger cell, it asks the core to hand the phone over. A phone on the move may
use another cell as well as this one: each carries all its packets, with the numbers the phone and the core gave them, so
whoever gets one twice can tell. The phone says which other cell it uses, and the cell tells the core.

A cell is on a carrier: 5MHz of a cellular band, paired downlink and uplink (see `cc.internal.net.bands`). It sends
its system information on the carrier's beacon channel, and listens on an uplink channel of its own, which phones
learn from its system information. Each phone attached here gets a downlink channel of its own, unique here where
there are enough, so phones aren't woken (nor the server kept busy) by each other's packets. The cell sends a phone's
frames on the beacon channel, which every phone of the carrier listens on, until the phone says it's listening on its
own channel.

One cell may serve several networks, each with its own core, as operators who share a cell site do (like LTE's
multi-operator core networks). Its system information names each network, with the certificate that network's
operator gave the cell. A phone says which of them it chose; the cell takes it to that network's core, and carries its
packets through that core's tunnel. A network whose core is lost is no longer named, and its phones move on, while the
cell carries on serving the others.

One computer may run several cells, each on a carrier of its own: a cell site with several bands, say, a low one which
reaches far and a high one with room for many phones. They share the computer's modem, each with an interface of its
own, and the tunnels' port. The computer's first cell has the computer's ID; each further one has an ID of its own
(see `cc.internal.net.cell.common`'s `carrier_cell`), which its frames are from and to. So to phones each is a cell like
any other, and they're handed over between two of a site's cells as between any two.

@local
]]

local bands = require "cc.internal.net.bands"
local common = require "cc.internal.net.cell.common"
local recent = require "cc.internal.net.recent"

-- How long to keep a handed-over phone's confirmation which came before the core's word, in seconds, and how many.
local EARLY_CONFIRM_TIME, MAX_EARLY_CONFIRMS = 5, 16

-- How often to tell a computer that we don't know it as a phone, in seconds, and how many computers to keep track of.
local UNKNOWN_INTERVAL, MAX_UNKNOWN = 1, 64

-- How many phones to remember the network of, which they last asked to attach through.
local MAX_ASKED = 256

local is_id = common.is_id

--- The name of the interface cells use, on their modem. A computer's further cells add their carrier's name.
local INTERFACE = "cell.tower"

local Tower = {}
Tower.__index = Tower

-- A network the cell serves: what its core sends goes to `control`, and `stop` stops serving it.
local Link = {}
Link.__index = Link

--[[- Start a cell.

@tparam {
    stack = table, crypto = table, modem = string, kind = string, carrier = number, ul = number, id? = number,
    interval? = number, fixed_interval? = boolean, core_interval? = number, area? = number,
    pos? = { number, number, number },
    service? = string, name? = string, sign = function(data:string):string,
    epoch = function():number, can_serve? = function(core:number):boolean,
    network? = string, certificate? = string, core? = number, tunnel_key? = string, control? = function(message:table),
    carriers? = { number... },
} options The stack; the `crypto` API; the modem phones are on, and what kind it is (`"wireless"` or `"ender"`); the
carrier the cell is on (its beacon channel) and the cell's own uplink channel on it; the cell's ID, if it isn't the
computer's (it's one of the computer's further cells); how often to send system
information, in seconds, whether that was set for this cell, so its core can't change it, and how often its core said
(to go back to if it's no longer set for this cell); this cell's tracking
area; where it is (its computer's block position), which it says in its system information so phones can work out
where they are, if it's given; `"sms"` for a cell which only carries messages (a satellite, say: phones use it only
when nothing better will do, and it carries none of their packets); its site's name, which it says in its system
information for people to read, if it has one; a way to sign with the cell's key; the time, as `os.epoch("utc")` gives; and whether the cell can serve a
network's phones now, given the address of its core (a relay can't while its own phone has no service, and stops naming
that network, so its phones move to another cell). It may also be given the first network to serve, as `add_network`
takes it.
@treturn table The cell.
]]
local function new(options)
    local stack = options.stack
    local carrier = bands.carrier(options.carrier)
    if not carrier then error("Not a carrier: " .. tostring(options.carrier), 2) end
    if bands.carrier_of(options.ul) ~= options.carrier or not common.is_uplink(options.ul) then
        error("Not an uplink channel of the carrier: " .. tostring(options.ul), 2)
    end
    local self = setmetatable({
        stack = stack, crypto = options.crypto, interface = INTERFACE, area = options.area or 0,
        sign = options.sign, epoch = options.epoch, id = common.is_id(options.id) and options.id or stack.id,
        carrier = options.carrier, ul = options.ul, band = carrier.band, dl_range = carrier.downlink,
        interval = common.is_interval(options.interval) and options.interval or common.DEFAULT_INTERVAL,
        fixed_interval = options.fixed_interval == true,
        core_interval = common.is_interval(options.core_interval) and options.core_interval or nil,
        pos = common.is_position(options.pos) and { options.pos[1], options.pos[2], options.pos[3] } or nil,
        service = options.service == "sms" and "sms" or nil,
        name = common.is_site_name(options.name) and options.name or nil,
        can_serve = options.can_serve or function() return true end,
        links = {}, phones = {}, downlinks = {}, early_confirms = recent.new(MAX_EARLY_CONFIRMS, EARLY_CONFIRM_TIME, stack.clock),
        unknown = recent.new(MAX_UNKNOWN, UNKNOWN_INTERVAL, stack.clock), asked = recent.new(MAX_ASKED),
    }, Tower)
    self.core_interval = self.core_interval or self.interval
    if self.id ~= stack.id then self.interface = INTERFACE .. "." .. bands.carrier_name(self.carrier) end

    self:set_modem(options.modem, options.kind)
    self.frame_handler = stack:on_frame(common.FRAME, function(interface, src, body, _, dst)
        if interface.name == self.interface and dst == self.id then self:radio(src, body) end
    end, true)
    -- A computer's cells share the tunnels' port: each tunnel has a key of its own, which says whose a packet is.
    -- (The stack keeps them: `{ socket, towers = { tower... } }`.)
    local site = stack.cell_site
    if not site then
        site = { towers = {} }
        -- Tunnels carry phones' packets whole, so need more room than programs' datagrams.
        site.socket = assert(stack:udp_open(common.CELL_TUNNEL_PORT, function(data)
            for _, tower in ipairs(site.towers) do
                if tower:downlink(data) then return end
            end
        end, common.TUNNEL_LIMITS))
        stack.cell_site = site
    end
    site.towers[#site.towers + 1] = self
    self.site, self.socket = site, site.socket
    if options.network then self:add_network(options.network, options) end
    -- Cells which start together don't send together, which would bunch up the work of delivering their system
    -- information.
    self.beacon_timer = stack:schedule(math.random() * self.interval, function() self:beacon() end)
    return self
end

--[[- Put the cell's interface on a modem: when it starts, or when its modem was replaced (as when a block is moved).

@tparam string modem The modem's peripheral name.
@tparam string kind `"wireless"` or `"ender"`.
]]
function Tower:set_modem(modem, kind)
    local stack = self.stack
    if stack.interfaces[self.interface] then stack:remove_interface(self.interface) end
    local interface = stack:add_interface(self.interface, modem, kind, {
        band = self.band, listen = { self.ul }, broadcast = self.carrier, reply = self.ul,
        to = function(phone) return self:channel_to(phone) end,
        -- A computer's further cells send as themselves, not as the computer.
        id = self.id ~= stack.id and self.id or nil,
    })
    -- Cells don't take part in the network stack's own business on this interface.
    interface.no_rip = true
    self.modem = modem
end

--[[- Change what the cell says about itself, at once: phones here keep their service, and hear of it in the next
system information.

@tparam {
    interval? = number, pos? = { number, number, number }, service? = string, name? = string,
} settings How often to send system information, in seconds (or `nil`, as the core says); where the cell is (or `nil`
not to say); `"sms"` if it only carries messages; and its site's name (or `nil` for none).
]]
function Tower:configure(settings)
    self.pos = common.is_position(settings.pos) and { settings.pos[1], settings.pos[2], settings.pos[3] } or nil
    self.service = settings.service == "sms" and "sms" or nil
    self.name = common.is_site_name(settings.name) and settings.name or nil
    local interval, fixed = self.core_interval, false
    if common.is_interval(settings.interval) then interval, fixed = settings.interval, true end
    self.fixed_interval = fixed
    if interval ~= self.interval then
        -- Sending more often starts now, not once the old wait is over.
        self.interval = interval
        self.stack:cancel(self.beacon_timer)
        self.beacon_timer = self.stack:schedule(math.random() * interval, function() self:beacon() end)
    end
end

-- The channel to send a phone's frames on: its own, once it has said it's listening there, or else the beacon channel,
-- which every phone of the carrier listens on.
function Tower:channel_to(phone)
    local context = self.phones[phone]
    if context and context.dl and context.dl_heard then return context.dl end
    return self.carrier
end

-- Give a phone a downlink channel of its own: the first which no other phone here has, or, if there are more phones
-- than channels, the one the fewest share. The beacon channel is everyone's.
function Tower:assign(context)
    if context.dl then return context.dl end
    local best, best_count
    for channel = self.dl_range[1], self.dl_range[2] do
        if channel ~= self.carrier then
            local count = self.downlinks[channel] or 0
            if count == 0 then
                best = channel
                break
            end
            if not best_count or count < best_count then best, best_count = channel, count end
        end
    end
    context.dl, context.dl_heard = best, false
    self.downlinks[best] = (self.downlinks[best] or 0) + 1
    return best
end

-- A phone's downlink channel is free again.
local function release(tower, context)
    local channel = context.dl
    if not channel then return end
    context.dl = nil
    local count = (tower.downlinks[channel] or 1) - 1
    tower.downlinks[channel] = count > 0 and count or nil
end

-- Stop serving a network: its phones here lose service, and find another cell.
local function drop(tower, link)
    tower.links[link.network] = nil
    for phone, context in pairs(tower.phones) do
        if context.link == link then
            release(tower, context)
            tower.phones[phone] = nil
        end
    end
    for phone, asked in tower.asked:each() do
        if asked == link then tower.asked:remove(phone) end
    end
end

--[[- Serve a network: name it in our system information, and take its phones to its core.

@tparam string network The network's name.
@tparam {
    certificate = string, core = number, tunnel_key = string, control = function(message:table), carriers? = { number... },
    time_zone? = number,
} options The cell's certificate from the network's operator; the address of its core, and the key for the tunnel to
it; a way to send that core control messages; the carriers that network's cells use, to name in our system
information, so its phones listen for them; and the network's time zone, in minutes ahead of UTC, if it says one
(phones set their clocks by it).
@treturn table The network's link: give it what the core sends (`link:control(message)`), and stop serving the network
with `link:stop()`. Stopping the last network the cell serves stops the cell.
]]
function Tower:add_network(network, options)
    local old = self.links[network]
    if old then drop(self, old) end
    local link = setmetatable({
        tower = self, network = network, certificate = options.certificate, core = options.core,
        control_send = options.control, path = {}, by_teid = {},
        carriers = common.is_carriers(options.carriers) and options.carriers or { self.carrier },
        time_zone = common.is_time_zone(options.time_zone) and options.time_zone or nil,
        tunnel = common.new_sealer(self.crypto, options.tunnel_key, common.UPLINK, common.DOWNLINK, self.epoch),
    }, Link)
    self.links[network] = link
    return link
end

--- Handle a control message from this network's core.
--
-- @param message The message.
function Link:control(message)
    self.tower:control(message, self)
end

--- Stop serving this network. Its phones here lose service, and find another cell.
function Link:stop()
    local tower = self.tower
    if tower.links[self.network] ~= self then return end
    drop(tower, self)
    if next(tower.links) == nil then tower:stop() end
end

-- The network a phone chose here, by name: or, if it names none, our only one. A phone which names a network we don't
-- serve (one we stopped serving a moment ago, say) isn't taken to another, as its own network's core couldn't answer.
function Tower:link_for(network)
    if network ~= nil then return self.links[network] end
    local only, count = nil, 0
    for _, other in pairs(self.links) do only, count = other, count + 1 end
    if count == 1 then return only end
    return nil
end

-- Broadcast system information, every few seconds, naming the networks we can serve phones of now.
function Tower:beacon()
    self.beacon_timer = self.stack:schedule(self.interval, function() self:beacon() end)
    local names = {}
    for name in pairs(self.links) do names[#names + 1] = name end
    table.sort(names)
    local networks = {}
    for _, name in ipairs(names) do
        local link = self.links[name]
        -- A relay too many relays from the core can't carry the biggest packets, so doesn't serve.
        if #link.path <= common.MAX_PATH and self.can_serve(link.core) and #networks < common.MAX_SIB_NETWORKS then
            networks[#networks + 1] = {
                network = name, certificate = link.certificate, path = link.path, carriers = self:carriers_of(link),
                time_zone = link.time_zone,
            }
        end
    end
    if not networks[1] then return end
    local load = 0
    for _ in pairs(self.phones) do load = load + 1 end
    -- The same as last time, apart from the time, is sent again as it was, unless it was signed a while ago: phones
    -- needn't check what they've checked before.
    local sib
    sib, self.last_sib = common.make_sib({
        cell = self.id, area = self.area, load = math.min(1, load / 32), time = self.epoch(), networks = networks,
        ul = self.ul, interval = self.interval, pos = self.pos, service = self.service, name = self.name, sign = self.sign,
    }, self.last_sib)
    self.stack:send_frame(self.interface, -1, common.FRAME, sib)
end

-- The carriers to name for a network: its own, as its core said, and those this computer's other cells serve it on, if
-- there's room. (A computer which several networks share may have a cell on a carrier which isn't the network's own:
-- its phones here should listen for that cell too, without waiting until they next listen on every carrier.)
function Tower:carriers_of(link)
    local carriers = link.carriers
    for _, other in ipairs(self.site.towers) do
        if other ~= self and other.links[link.network] then
            local named = false
            for _, carrier in ipairs(carriers) do named = named or carrier == other.carrier end
            if not named and #carriers < common.MAX_SPECTRUM then
                -- A list of our own: the network's is its core's to change.
                if carriers == link.carriers then carriers = { table.unpack(carriers) } end
                carriers[#carriers + 1] = other.carrier
            end
        end
    end
    return carriers
end

function Tower:to_phone(phone, message)
    self.stack:send_frame(self.interface, phone, common.FRAME, message)
end

-- A frame from a phone.
function Tower:radio(phone, message)
    if type(message) ~= "table" then return end
    local op = message.op
    if (op == "attach" or op == "activate") and common.is_network(message.network) and type(message.handshake) == "string"
        and (op == "attach" or type(message.tag) == "string") then
        -- The phone names its own network, and the one it chose here (`via`): a phone of another network may be
        -- roaming, or activating through ours, and that network's core knows whether it carries the phone's.
        local link = self:link_for(message.via or message.network)
        if not link then return end
        if op == "attach" then self:ask(phone, link) end
        -- A phone attaching (again) only listens on the beacon channel, not on the channel it had here before. (Anyone
        -- can send this for the phone, which only costs it its own channel until it next says it's there.) A frame it
        -- sent before attaching may still arrive after this, held back on the way, saying it listens there: only
        -- believe frames sealed from now on.
        local context = self.phones[phone]
        if context then context.dl_heard, context.dl_since = false, common.counter_now(self.epoch) end
        link.control_send({
            op = op, phone = phone, handshake = message.handshake, tag = op == "activate" and message.tag or nil,
            network = message.network ~= link.network and message.network or nil,
        })
    elseif op == "resume" and common.is_network(message.network) and type(message.sealed) == "table" then
        -- A phone whose cell went quiet asks to carry on through us, without attaching again. Only its network's core
        -- can open what it sent, and says whether to take it, as for a handover.
        local link = self:link_for(message.via or message.network)
        if not link then return end
        self:ask(phone, link)
        link.control_send({ op = "resume", phone = phone, sealed = message.sealed })
    elseif op == "attach_complete" and type(message.data) == "string" then
        local link = self:link_for(message.via)
        if link then link.control_send({ op = "attach_complete", phone = phone, data = message.data }) end
    elseif op == "activate_finish" and type(message.handshake) == "string" then
        local link = self:link_for(message.via)
        if link then link.control_send({ op = "activate_finish", phone = phone, handshake = message.handshake }) end
    elseif op == "data" then
        local context = self.phones[phone]
        -- A phone we've forgotten (we restarted, or the core did) would wait a long time for an answer. Tell it, so
        -- it can check, and attach again. Anyone can send such a frame, so not too often.
        if not context then return self:say_unknown(phone) end
        local value, sealed_at
        if context.active then value, sealed_at = context.sealer:open(message.sealed) end
        if type(value) ~= "table" then return end
        local link = context.link
        -- The phone says it's listening on its own downlink channel: send it its frames there from now on. (Its
        -- packets, messages and pings say so too, once it has heard of the channel.)
        if value.dl ~= nil and value.dl == context.dl and sealed_at > (context.dl_since or 0) then
            context.dl_heard = true
        end
        -- The phone is back after losing its cell for a while, and says when it last heard from one: its core sends again
        -- what it sent since, until the phone asked (when it sealed this). What came after, it has.
        if type(value.resync) == "number" then
            link.control_send({
                op = "replay", teid = context.teid, since = value.resync, before = common.counter_time(sealed_at),
            })
        end
        -- The phone says which other cell it uses at once with us (or none), and since when (by its clock): its core
        -- hears each change, once.
        if type(value.links_at) == "number" and value.links_at > (context.links_at or 0) and value.links_at <= sealed_at
            and (value.also == false or is_id(value.also)) then
            context.links_at = value.links_at
            link.control_send({
                op = "links", teid = context.teid, also = value.also, since = value.links_at, first = value.first == true,
            })
        end
        if type(value.p) == "string" then
            -- A cell which only carries messages carries no packets: its phones have no route for them anyway.
            if self.service == "sms" then return end
            -- Up the tunnel to the gateway.
            local sealed = link.tunnel:seal({ teid = context.teid, packet = value.p, n = value.n })
            if sealed then
                local ok, err = self.stack:udp_send(self.socket, link.core, common.TUNNEL_PORT, sealed)
                if not ok then self.stack.log("Cell couldn't tunnel a phone's packet: " .. tostring(err)) end
            end
        elseif type(value.sms) == "table" then
            link.control_send({ op = "sms", teid = context.teid, id = value.sms.id, to = value.sms.to, text = value.sms.text })
        elseif value.sms_ack ~= nil then
            link.control_send({ op = "sms_ack", teid = context.teid, id = value.sms_ack })
        elseif value.ping ~= nil then
            -- The phone is checking we still know it. It may not have heard which channel is its own. What it said comes
            -- back to it, so it can tell how long we took.
            local pong = type(value.ping) == "number" and value.ping or true
            self:to_phone(phone, { op = "data", sealed = context.sealer:seal({ pong = pong, dl = context.dl }) })
        elseif is_id(value.target) and value.target ~= self.id
            and (not context.handing_over or self.stack.clock() - context.handing_over > 5) then
            -- The phone hears another cell better. If the handover doesn't happen, it may ask again later.
            context.handing_over = self.stack.clock()
            link.control_send({ op = "handover", teid = context.teid, target = value.target })
        end
    elseif op == "confirm" and type(message.sealed) == "table" then
        -- A phone handed over to us. The core's word about it comes over the backhaul, which may be slower than the
        -- phone over the air (through a relay's own phone, say), so keep the phone's confirmation until it does.
        if self.phones[phone] then return self:confirm(phone, message.sealed) end
        self.early_confirms:add(phone, message.sealed)
    end
end

-- Remember which network a phone asked to attach through. A cell which serves several networks only lets a network's
-- core take over a phone from another's when the phone asked for that network.
function Tower:ask(phone, link)
    -- Anyone can send an attach, as from any phone. Forgetting only costs a phone moving between two networks here
    -- another try.
    self.asked:add(phone, link)
end

-- Tell a computer which thinks it's one of our phones that we don't know it.
function Tower:say_unknown(phone)
    if self.unknown:get(phone) then return end
    self.unknown:add(phone)
    self:to_phone(phone, { op = "unknown" })
end

-- A phone handed over to us says it's here: tell its core to send its packets our way, and tell the phone we heard.
-- It says so until we answer, as either frame may be lost.
function Tower:confirm(phone, sealed)
    local context = self.phones[phone]
    if not context then return end
    local value = context.sealer:open(sealed)
    if type(value) ~= "table" or value.confirm ~= true then return end
    if not context.active then
        context.active = true
        context.link.control_send({ op = "path_switch", teid = context.teid })
    end
    -- The phone isn't listening on its own channel here yet: this goes on the beacon channel, and says what it is.
    self:to_phone(phone, { op = "data", sealed = context.sealer:seal({ confirmed = true, dl = self:assign(context) }) })
end

-- Forget a phone's context.
local function forget(tower, context)
    if context.link.by_teid[context.teid] == context then context.link.by_teid[context.teid] = nil end
    if tower.phones[context.phone] == context then tower.phones[context.phone] = nil end
    release(tower, context)
end

--[[- Handle a control message from a core.

@param message The message.
@tparam[opt] table link The link of the network whose core sent it: see [`Tower:add_network`]. A cell which serves one
network needn't say.
]]
function Tower:control(message, link)
    link = link or self:link_for(nil)
    if type(message) ~= "table" or not link or self.links[link.network] ~= link then return end
    local op = message.op
    if op == "attach_reply" and is_id(message.phone) then
        self:to_phone(message.phone, { op = "attach_reply", handshake = message.handshake })
    elseif op == "reject" and is_id(message.phone) then
        self:to_phone(message.phone, { op = "reject", reason = message.reason })
    elseif (op == "activate_reply" or op == "activate_accept") and is_id(message.phone) then
        self:to_phone(message.phone, { op = op, handshake = message.handshake, data = message.data })
    elseif op == "sms" and is_id(message.teid) then
        local context = link.by_teid[message.teid]
        if context and context.active then
            local sms = { id = message.id, from = message.from, text = message.text }
            local sealed = context.sealer:seal({ sms = sms })
            if sealed then self:to_phone(context.phone, { op = "data", sealed = sealed }) end
        end
    elseif op == "dns" and is_id(message.teid) then
        -- The DNS servers and domain our phones are given changed.
        local context = link.by_teid[message.teid]
        if context and context.active then
            local sealed = context.sealer:seal({ dns = { servers = message.servers, domain = message.domain } })
            if sealed then self:to_phone(context.phone, { op = "data", sealed = sealed }) end
        end
    elseif op == "sms_sent" and is_id(message.teid) then
        -- The core has a message the phone sent (or won't take it).
        local context = link.by_teid[message.teid]
        if context and context.active then
            local sealed = context.sealer:seal({ sms_sent = { id = message.id, ok = message.ok, error = message.error } })
            if sealed then self:to_phone(context.phone, { op = "data", sealed = sealed }) end
        end
    elseif op == "context" and is_id(message.phone) and is_id(message.teid)
        and type(message.key) == "string" and #message.key == 32 then
        -- A phone is attached (or handed over) through one network at a time. One network's core doesn't get to take
        -- a phone which is here through another, unless the phone asked to attach through it.
        local old = self.phones[message.phone]
        if old and old.link ~= link and self.asked:get(message.phone) ~= link then return end
        if old then forget(self, old) end
        -- (The core may give us a phone we have again. It has the same key, so it must be the same sealer, for no two
        -- messages to have the same counter.)
        local sealer = old and old.key == message.key and old.sealer
            or common.new_sealer(self.crypto, message.key, common.DOWNLINK, common.UPLINK, self.epoch)
        local context = {
            phone = message.phone, teid = message.teid, link = link, active = not message.handover,
            key = message.key, sealer = sealer,
        }
        self.phones[message.phone] = context
        link.by_teid[message.teid] = context
        if context.active then
            -- Sent on the beacon channel, as the phone doesn't know its own yet.
            local sealed = context.sealer:seal({ address = message.address, dl = self:assign(context) })
            if sealed then self:to_phone(message.phone, { op = "accept", sealed = sealed }) end
        end
        -- The phone may have arrived already.
        local early = self.early_confirms:get(message.phone)
        self.early_confirms:remove(message.phone)
        if early and not context.active then self:confirm(message.phone, early) end
    elseif op == "handover_go" and is_id(message.teid) and is_id(message.target) then
        local context = link.by_teid[message.teid]
        if context then
            self:to_phone(context.phone, { op = "handover", sealed = context.sealer:seal({ target = message.target }) })
        end
    elseif op == "path" and common.is_path(message.path) then
        -- The relays our backhaul to this network's core goes through, which phones on them mustn't use us.
        link.path = message.path
    elseif op == "carriers" and common.is_carriers(message.carriers) then
        -- The network's administrator changed its carriers.
        link.carriers = message.carriers
    elseif op == "interval" and common.is_interval(message.interval) then
        self.core_interval = message.interval
        if not self.fixed_interval then self.interval = message.interval end
    elseif op == "time_zone" then
        -- The network's administrator set its time zone (`tz`, in minutes), or said it has none.
        link.time_zone = common.is_time_zone(message.tz) and message.tz or nil
    elseif op == "release" and is_id(message.teid) then
        local context = link.by_teid[message.teid]
        if context then forget(self, context) end
    end
end

-- A packet for a phone, down a tunnel from a gateway. Returns whether it came down one of this cell's tunnels.
function Tower:downlink(data)
    -- Only a core has its tunnel's key, and the sealer refuses replays, so where it came from doesn't matter. (It
    -- isn't always the address we reached the core at: a relay's tunnel comes from the core's gateway address.) Each
    -- network's tunnel has its own key: the one which opens it says whose it is.
    for _, link in pairs(self.links) do
        local inner = link.tunnel:open(data)
        if inner ~= nil then
            local context = type(inner) == "table" and link.by_teid[inner.teid]
            if not context or not context.active or type(inner.packet) ~= "string" or self.service == "sms" then return true end
            local sealed = context.sealer:seal({ p = inner.packet, n = inner.n })
            if sealed then self:to_phone(context.phone, { op = "data", sealed = sealed }) end
            return true
        end
    end
    return false
end

--- Stop the cell, for every network it serves.
function Tower:stop()
    if self.stopped then return end
    self.stopped = true
    self.stack:cancel(self.beacon_timer)
    -- The tunnels' socket closes with the computer's last cell.
    local site = self.site
    for i = #site.towers, 1, -1 do
        if site.towers[i] == self then table.remove(site.towers, i) end
    end
    if not site.towers[1] then
        self.stack:udp_close(site.socket)
        if self.stack.cell_site == site then self.stack.cell_site = nil end
    end
    self.stack:off_frame(common.FRAME, self.frame_handler)
    if self.stack.interfaces[self.interface] then self.stack:remove_interface(self.interface) end
    self.links, self.phones, self.downlinks, self.asked = {}, {}, {}, recent.new(MAX_ASKED)
end

return {
    new = new,
    INTERFACE = INTERFACE,
}
