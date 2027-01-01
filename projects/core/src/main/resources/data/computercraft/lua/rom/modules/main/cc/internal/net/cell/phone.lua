-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[- A phone: picks a cell of its network, attaches, and keeps its address and connections while it moves.

> [!DANGER]
> This is an internal module and SHOULD NOT be used in your own code. Use the `cell` program instead.

The phone listens for cells' system information, and only believes cells with a certificate from its operator. It
attaches through the strongest, with a `Noise_IK` handshake with the operator's key (which it knows from its SIM), and
gets an address. Packets go over a virtual interface named `cell`, sealed with the key it shares with its cell, with a
default route through it.

Every couple of seconds, it compares its cell with the others it hears. If another is 3 dB stronger for two seconds, it
tells its cell, which hands it over. If its cell goes quiet, it attaches again through the best one, keeping its
address.

On the move (as how far away cells are says), a cell may be gone in a moment, and another take its place. So the phone
looks closer: every quarter of a second, going by the last thing it heard from each cell. When it has heard nothing from
its own for half a second it asks whether it's there, and without an answer, asks another cell to take it at once. It
sends again what it sent since it last heard its cell, with the same numbers, so what did get through isn't taken twice.

And it uses a second cell at once with its own, at another site if it can (unless it was told not to, or it's a relay):
every packet goes through both, and its network sends every packet to both, so losing either costs nothing. The better
one is its own, for all the phone says it's doing. When the other is lost, or there's a better one, it asks that cell to
take it while it keeps its own. Once it has stood still for a while, it goes back to one.

A cell may be heard well enough, yet not hear the phone (at the edge of its coverage, say). So when an attach through a
cell gets no answer, the phone leaves that cell alone for a while (longer each time it happens again) and attaches
through the next best, of a partner if need be: only once there's nothing else does it try that cell again.

Roaming: where it can't hear its own network, the phone uses a cell of a network its operator has an agreement with (a
partner). Its operator tells it which those are, and the keys their cells are certified with, each time it attaches. It
still attaches to its own network's core, through the partner's cell and core, and keeps its address. It stays on its
own network until it loses it, and goes back to it once its own network's best cell has been stronger than the one it
roams on for a few seconds. Moving between networks, it attaches again rather than being handed over. Having just
started (or been activated), it listens for a few seconds before it uses a partner's cell, as it may not have heard
its own network's yet, and would stay on the partner's. It can also be
told to use one network only: any network, even one it doesn't know has an agreement with its own, which it tries.

Some partners are as good as home (like LTE's equivalent networks): for national roaming between two operators, or where
the phone's own network has a core but no cells (a full MVNO). The phone treats their cells as its own network's: it
uses them as readily, isn't roaming there, and stays on them until it loses them. It can activate through a partner's
cell too, where its network has none: it tries the strongest cell of each network around until one passes it on.

Agreements change, and the phone only hears of them when it attaches. So where it has heard neither its own network nor
a partner's for a few seconds, it tries the cells of other networks too, strongest first, as real phones do. (Not
straight away: every cell around should be heard first, and the phone can only check its own network's cells once it
has heard from them since it was activated or started.) The other network's core passes the attach on to its own if
they have an agreement, and turns it away if not. A network which turned it away is left alone for a minute. Its cells
can't be checked until the phone learns its key, but nothing depends on them: the handshake is with the phone's own
operator, end to end.

A cell may serve several networks (operators may share one), naming each in its system information. The phone
checks each network's part with that network's key, and chooses a cell and one of its networks together: the best
network first, then the strongest cell. It says which network it chose when it attaches, and the cell takes it to that
network's core. A shared cell may be a handover target for any network it serves, and a roaming phone whose cell also
serves its own network goes home through that same cell.

Cells are on carriers (5MHz of a cellular band; see `cc.internal.net.bands`). A cell's system information says which
uplink channel reaches it, how often it's sent, and which carriers its network uses. While the phone isn't attached,
it listens on every carrier's beacon channel, to find cells. Once attached, it only listens on its own carrier, the
carriers of networks it may use now, and the downlink channel its cell gave it, with a short listen on every carrier
every minute or so. It waits longer for a cell which sends its system information less often, and anything sealed its
cell sends counts as hearing from it.

Radio frames get lost, and cells and cores restart and forget their phones. So the phone checks its cell still knows
it, every few seconds when nothing else has come from it, and attaches again if it doesn't. It says it has arrived at a
new cell until the cell answers. And it sends each message until the network says it has it.

Anyone in range can send a frame which says it's from the phone's cell. Whatever can't be checked (a refusal, or a
handshake message which doesn't read) never stops the phone waiting for the real answer. Nor can system information
with a cell's ID which doesn't check out change what the phone believes of a cell whose did: which channel reaches it,
how often it sends, where it is, and which networks it serves.

@local
]]

local codec = require "cc.net.codec"
local bands = require "cc.internal.net.bands"
local noise = require "cc.internal.net.noise"
local certificate = require "cc.internal.net.certificate"
local common = require "cc.internal.net.cell.common"
local recent = require "cc.internal.net.recent"
local core = require "cc.internal.net.cell.core"
local solver = require "cc.internal.locate"
local tcp = require "cc.internal.net.tcp"
local PROLOGUE, ACTIVATE_PROLOGUE = core.PROLOGUE, core.ACTIVATE_PROLOGUE

-- Signals below this, in dBm, are too weak to use.
local NO_SERVICE = -100
-- How much stronger, in dB, and for how long, in seconds, another cell must be to move to it.
local HYSTERESIS, TIME_TO_TRIGGER = 3, 2
-- How often to compare cells, and how long a cell may be silent before we give up on it.
local MEASURE_INTERVAL, SILENCE = 1, 4
-- How long to wait for an attach to finish, and the longest to wait before trying again.
local ATTACH_TIMEOUT, MAX_RETRY = 5, 60
-- How many system information broadcasts to average a cell's signal over.
local SAMPLES = 3
-- How many cells (of any network) to remember, and for how long after they go quiet, in seconds. Anyone can send
-- system information, so there's a limit.
local MAX_HEARD, FORGET = 32, 30
-- How far away each cell which says where it is was, lately, to work out where we are and how we're moving: for how
-- long, in seconds, how many times at most, and how far apart in time at least (frames from our cell come in bursts).
local TRACK_WINDOW, TRACK_SAMPLES, TRACK_SPACING = 10, 8, 0.4
-- How many events (attaching, moving between cells, losing service) to remember.
local MAX_EVENTS = 20
-- How often to ask a quiet cell whether it still knows us, in seconds, and how many times in a row it may not answer.
local CHECK_INTERVAL, CHECK_MISSES = 5, 4
-- The same, once there's reason to think it has forgotten us.
local FAST_INTERVAL, FAST_MISSES = 1, 3
-- How many times to tell a new cell we've arrived, a second apart, before giving up on it.
local CONFIRM_TRIES = 5
-- How long a refusal has to be followed by the real answer, in seconds: anyone can send a refusal.
local REJECT_GRACE = 1
-- Messages: how many may wait to be sent, how often they're sent again, in seconds, how many times, and how many
-- received messages to remember, to tell when one comes twice.
local MAX_OUTBOX, MESSAGE_RETRY, MESSAGE_TRIES, MAX_SEEN = 20, 5, 12, 128
-- How many roaming partners a phone takes from its operator.
local MAX_PARTNERS = 16
-- How long a roaming phone's own network must be stronger than the network it's on (by HYSTERESIS), in seconds, before
-- it goes back.
local HOME_TIME = 5
-- How long to leave a network alone after it turned the phone away (or didn't answer), in seconds.
local FORBIDDEN_TIME = 60
-- How many networks which turned us away, and cells which didn't answer, to remember. Anyone can make them up.
local MAX_FORBIDDEN, MAX_FAILED = 64, 64
-- How long a phone must search without finding a cell of its own network or a partner's before it tries other
-- networks, in seconds: long enough to hear every cell around.
local SCAN_TIME = 3
-- How long to leave a cell an attach through it got no answer from, in seconds: at first, then twice as long each time it
-- happens again, up to the most.
local FAILED_TIME, MAX_FAILED_TIME = 30, 300
-- On the move, for how long it's left alone at most, in seconds: it may hear us well a few blocks on.
local MOVING_FAILED_TIME = 5
-- How many cells to try activating through, at most. Each which doesn't answer takes ATTACH_TIMEOUT.
local MAX_ACTIVATION_CELLS = 8
-- How many intervals a cell may be silent before we give up on it (but never less than SILENCE), when there's another
-- cell to go to.
local SILENT_INTERVALS = 3
-- How many intervals (but never less than FADE, in seconds) our cell may be silent before we take it that we've lost
-- it for now, behind a hill, say: we show no bars, hold our packets, and move to another cell if there's one.
local FADE_INTERVALS, FADE = 1.5, 2
-- How long, in seconds, to wait for a silent cell to come back, when there's no other cell of our network to go to:
-- going anywhere else isn't possible anyway, and the cell and our network keep us as we were.
local GRACE = 20
-- How much stronger than the weakest usable signal, in dB, a cell must be to resume through it while ours is silent.
-- Phones transmit 7 dB weaker than cells, so one only just heard may not hear us.
local RESUME_MARGIN = 8
-- How long to wait for a cell to answer a resume, in seconds, before trying another (or attaching again).
local RESUME_TIMEOUT = 3
-- Packets sent while we've no cell to send them through: how many to hold at most, and for how long, in seconds.
local MAX_HELD, HOLD_TIME = 32, 10
-- Packets we sent lately, to send again if we lost our cell just before: for how long, in seconds.
local SENT_TIME = 4
-- We're on the move while a cell's distance has changed by this much, in blocks, in the last so many seconds.
local MOVED, MOVING_TIME = 2, 10
-- While we're on the move: how often to look at our cells, and how long another cell must be stronger to move to it, in
-- seconds (with its last signal only, as the ones before it were from somewhere else).
local QUICK_INTERVAL, QUICK_TRIGGER = 0.25, 0.5
-- How long a cell of ours may be silent before we ask whether it's there, while we're on the move, in seconds; and how
-- long it then has to answer: twice as long as answers take, but at least and at most so long.
local PROBE_AFTER, MIN_PATIENCE, MAX_PATIENCE = 0.5, 0.25, 2
-- How long a second cell may be silent before we stop using it, in seconds. It's kept a while, as it's often back in a
-- moment, but makes way for any other.
local SECOND_SILENCE = 20
-- On the move, how long a cell we asked to take us has to answer before we also ask another, in seconds: twice as long as
-- the last one took, but at least so long (and at most RESUME_TIMEOUT, after which its answer no longer counts).
local MIN_RESUME = 0.4
-- How many of our network's packets to remember the numbers of, to tell when one comes twice.
local MAX_NUMBERS = 256
-- How many cells' keys to remember after we've left them, and for how long, in seconds: messages to one cell are all sealed
-- by one sealer, so no two are sealed with the same counter.
local MAX_SEALERS, SEALER_TIME = 32, 60
-- While camped (attached, or listening without a SIM): how often to listen on every carrier, for other networks and new
-- carriers, and for how long, in seconds; and how long to keep listening on a carrier a network was last heard naming.
local SCAN_PERIOD, SCAN_WINDOW, CARRIER_MEMORY = 60, 5, 300
-- How many networks to remember each carrier being named by. Anyone can make up networks, as many as they like.
local MAX_CARRIER_NETWORKS = 16
--- The name of the interface phones use, on their modem.
local INTERFACE = "cell.phone"

-- What a network is to us, best first: our own (or one we treat as home), a partner, or one we don't know to carry us.
-- Cells an attach through which got no answer lately come after all of those, whatever their network.
local HOME, PARTNER, OTHER, FAILED = 1, 2, 3, 4

--[[ Where cells which only carry messages (satellites, say) come among those, as a phone uses them only when nothing
better will do: our own network's after partners' full cells, other networks' after every full cell, even those of
networks we don't know. ]]
local HOME_MESSAGES, OTHER_MESSAGES = 2.5, 3.5

-- How a way to use a cell ranks, by what its network is to us and whether it only carries messages: lower is better.
local function order_of(class, messages_only)
    if not messages_only then return class end
    if class == HOME then return HOME_MESSAGES end
    return class == PARTNER and OTHER_MESSAGES or OTHER_MESSAGES + 0.25
end

-- Where cells on several bands will do, a phone uses the highest band whose cell is at least this strong, in dBm, as
-- phones do in LTE: higher bands have more room for phones, lower ones reach further. Below it, the strongest wins.
-- It's well above what's too weak to use (`NO_SERVICE`): a higher band fades fast behind a wall, and a phone which
-- stayed on one until it was nearly gone would lose its cell there, where it should have been handed down a band in
-- good time. So a higher band is only for where it has full bars.
local BAND_THRESHOLD = -70

--- How a cell's band ranks: its downlink's frequency, so higher bands rank higher.
--
-- @tparam table|nil cell The cell, as heard: its `ul` channel says where it is.
-- @treturn number The rank, or 0 if we don't know its band.
local function band_rank(cell)
    local _, band = bands.carrier_of(cell and cell.ul or 0)
    local info = band and bands.get(band)
    return info and info.downlink[1] or 0
end

-- How many certificates' issuers to remember: a phone hears a few dozen cells at most.
local MAX_ISSUERS = 64

-- What belongs to each cell we use, of what we keep while attached: see `from_cell.attaching.accept`.
local LINK_FIELDS = {
    "cell", "sealer", "dl", "version", "last_heard", "last_check", "unanswered", "fast_check", "probed", "last_probe",
    "unknown",
}

local Phone = {}
Phone.__index = Phone

-- The bands a phone may use, by name, from a list of them: or `nil`, for any, if the list isn't one.
local function band_set(list)
    if type(list) ~= "table" or list[1] == nil then return nil end
    local set = {}
    for _, name in ipairs(list) do
        local band = type(name) == "string" and bands.get(name)
        if band and band.downlink then set[name] = true end
    end
    return next(set) and set or nil
end

--[[- Start a phone.

@tparam {
    stack = table, crypto = table, modem = string, kind? = string, epoch = function():number,
    sim = { public = string, exchange = function(public:string):string },
    operator? = { network = string, key = string, signing = string, since? = number },
    partners? = { [string] = string }, equivalent? = { [string] = boolean }, selection? = string,
    on_partners? = function(partners:table, equivalent:table),
    on_renamed? = function(network:string, since:number|nil, was:string),
    on_change? = function(phone:table),
    on_message? = function(from:string, text:string),
    on_sent? = function(id:number, ok:boolean, reason:string|nil),
    on_activated? = function(info:table), relay? = function():boolean,
    bands? = { string... }, pinned? = number, on_time_zone? = function(minutes:number), two_links? = boolean,
} options The stack; the `crypto` API; the modem cells are heard on, and what kind it is (`"wireless"` or
`"ender"`); the time, as `os.epoch("utc")` gives; the
phone's SIM key; its operator's network name, X25519 key and Ed25519 signing key, if it has been activated (and, if
the network was renamed since, `since`: what it was given when it took the name); the
networks it may roam on, by name, with their signing keys, as its operator last gave them, and which of those it
treats as home; the only network it should use, if it has been told to use one; what to call when its operator gives it
other networks to roam on (or treat as home); what to call when its network has a new name, with the name, something
to give back as the operator's `since`, and the name it had; what to call
when its state changes; what to call with each message; what to call when the network has taken a message we sent (or
refused it, or it couldn't be sent); what to call when it's activated, with the operator's keys and its subscription,
to save them; whether this computer is a relay, whose cell's backhaul is this phone (so it avoids cells already as
many relays from the core as a chain may have); the only bands it may use, and the only cell, if it was told (as
`restrict` takes them); what to call with the time zone the phone's network says (in minutes ahead of UTC), each
time the phone attaches or moves to another cell where it says one, and whenever it says another; and whether it may use
two cells at once on the move (as it may unless this is `false`).
@treturn table The phone.
]]
local function new(options)
    local stack = options.stack
    local self = setmetatable({
        stack = stack, crypto = options.crypto, interface = INTERFACE, epoch = options.epoch,
        sim = options.sim, operator = options.operator, on_change = options.on_change or function() end,
        on_message = options.on_message or function() end, on_activated = options.on_activated or function() end,
        on_sent = options.on_sent or function() end, on_partners = options.on_partners or function() end,
        on_renamed = options.on_renamed or function() end,
        on_time_zone = options.on_time_zone or function() end,
        partners = options.partners or {}, equivalent = options.equivalent or {}, selection = options.selection,
        -- For each operator's key, when the newest certificate we've seen it give a cell expires (under the name we
        -- know its network by): a network which was renamed gives newer ones. And who issued each certificate heard.
        newest = {}, issuers = { by_cert = {}, count = 0 },
        relay = options.relay or function() return false end,
        allowed_bands = band_set(options.bands), pinned = common.is_id(options.pinned) and options.pinned or nil,
        cells = {}, heard = {}, events = {}, certificates = common.new_certificates(),
        forbidden = recent.new(MAX_FORBIDDEN, FORBIDDEN_TIME, stack.clock),
        failed = recent.new(MAX_FAILED, MAX_FAILED_TIME, stack.clock),
        state = options.operator and "searching" or "inactive", here = {},
        search = options.operator and { since = stack.clock(), retry = 2 } or nil,
        seen_messages = recent.new(MAX_SEEN), outbox = {}, next_message = math.random(0, 0x7FFFFFFF),
        started = stack.clock(),
        -- How to reach each cell heard (its uplink channel); the carriers networks were heard naming, by beacon
        -- channel, to each network and when; the channels we listen on, and when we last listened on every carrier
        -- (as if a minute ago: a phone without a SIM camps from the start, but has heard nothing yet).
        uplinks = {}, carriers = {}, listening = {}, last_scan = stack.clock() - SCAN_PERIOD,
        two_links = options.two_links ~= false,
        -- When we last noticed we'd moved, and last did what's done every second; how long cells take to answer (and
        -- to take us), in seconds; the last number we gave a packet, those sent lately, and which of our network's came already.
        moved_at = -math.huge, last_measure = -math.huge, answer_time = 0, resume_time = 0,
        number = common.counter_now(options.epoch), sent = {}, came = common.new_duplicates(MAX_NUMBERS),
    }, Phone)

    if options.operator and type(options.operator.since) == "number" then
        self.newest[options.operator.signing] = options.operator.since
    end
    self:set_modem(options.modem, options.kind or "wireless")
    self.frame_handler = stack:on_frame(common.FRAME, function(interface, src, body, signal, _, distance)
        if interface.name == self.interface then self:radio(src, body, signal, distance) end
    end, true)
    self.timer = stack:schedule(MEASURE_INTERVAL, function() self:measure() end)
    return self
end

--[[- Put the phone's interface on a modem: when it starts, or when its modem was replaced (as when a block is moved).

@tparam string modem The modem's peripheral name.
@tparam string kind `"wireless"` or `"ender"`.
]]
function Phone:set_modem(modem, kind)
    local stack = self.stack
    if stack.interfaces[INTERFACE] then stack:remove_interface(INTERFACE) end
    self.listening = {}
    local interface = stack:add_interface(INTERFACE, modem, kind, {
        band = "cellular", listen = {}, reply = 0,
        to = function(cell) return self.uplinks[cell] end,
    })
    interface.no_rip = true
    self.modem = modem
    self:update_listening()
end

-- How long a cell may be silent before we give up on it: longer for one which sends its system information less often.
local function silence(cell)
    return math.max(SILENCE, SILENT_INTERVALS * (cell and cell.interval or 0))
end

-- How long a cell may be silent before we take it it's gone for now.
local function fade(cell)
    return math.max(FADE, FADE_INTERVALS * (cell and cell.interval or 0))
end

-- Whether to listen on a network's carriers while camped: our own, those we treat as home, the one we're using, and
-- partners' (for coming back to, or moving between) while we roam or our cell only carries messages. Without a SIM,
-- every network's: we only listen, to see what's around.
function Phone:listens_for(network)
    if not self.operator then return true end
    if self:home_class(network) or network == self.via or network == self.selection then return true end
    -- Partners' too while roaming, or while our cell only carries messages: one of theirs may carry everything.
    return self.partners[network] ~= nil and (self:roaming() or self.state == "attached" and self:messages_only())
end

-- Whether we may listen (and send) on a carrier: it's in a band we may use.
function Phone:band_allowed(carrier)
    if not self.allowed_bands then return true end
    local _, band = bands.carrier_of(carrier or 0)
    return band ~= nil and self.allowed_bands[band] == true
end

-- Whether we may use a cell at all, as we were told: it's on a band we may use, and it's the cell we're pinned to, if
-- we're pinned to one.
function Phone:permits(id)
    if self.pinned ~= nil and id ~= self.pinned then return false end
    return self.allowed_bands == nil or self:band_allowed(self.uplinks[id])
end

--[[- Use only some bands, or only one cell: or any again.

A phone chooses its cell by itself, and nearly always should. But its user may know better: that a band is no use
where it is, or (for a relay, say, whose phone is its cell's way to the core) which cell it should always use. On
bands it may not use it doesn't listen either. Pinned to a cell, it uses no other: where it can't hear that cell, it
has no service.

@tparam[opt] { string... } band_list The bands it may use, by name, or `nil` for any.
@tparam[opt] number pinned The ID of the only cell it may use, or `nil` for any.
]]
function Phone:restrict(band_list, pinned)
    self.allowed_bands = band_set(band_list)
    self.pinned = common.is_id(pinned) and pinned or nil
    local second = self.state == "attached" and self.here.second
    if second and not self:permits(second.cell) then self:drop_second(self.here) end
    self:update_listening()
    if not self.operator then return end
    -- If we're on a cell we may no longer use, or attaching to one, look again.
    local state = self.state
    if (state == "attached" or state == "attaching") and self.cell ~= nil and not self:permits(self.cell) then
        if state == "attached" then self:event("lost", { cell = self.cell }) end
        self:enter("searching")
        self:attach()
    elseif state == "searching" or state == "rejected" then
        self:enter("searching")
        self:attach()
    end
end

--[[- Let the phone use two cells at once while it's on the move, or only one.

@tparam boolean enabled Whether it may. If not, it stops using a second cell at once.
]]
function Phone:set_two_links(enabled)
    self.two_links = enabled
    if self.state == "attached" and self.here.second and not enabled then self:drop_second(self.here) end
end

-- Whether a phone in a state camps: it's attached, or it only listens (it has no SIM). Searching, attaching or
-- activating, it listens on every carrier.
local function camps(state) return state == "attached" or state == "inactive" end

--[[- Work out which channels to listen on, and listen on them.

While searching (or activating), every carrier's beacon channel, to find cells. While camped (attached, or listening
without a SIM): our cell's carrier, the carriers the networks we listen for were heard naming lately, and our own
downlink channel; and every carrier, for a few seconds each minute (and first, without a SIM), for other networks and
carriers we don't know yet.
]]
function Phone:update_listening()
    local now, wanted = self.stack.clock(), {}
    local camped = camps(self.state)
    local scanning = not camped or now - self.last_scan >= SCAN_PERIOD
    if camped and now - self.last_scan >= SCAN_PERIOD + SCAN_WINDOW then
        self.last_scan, scanning = now, false
    end
    -- Since when we've listened on every carrier, or when we last stopped.
    if scanning then
        self.scan_since = self.scan_since or now
    elseif self.scan_since then
        self.scan_since, self.scan_ended = nil, now
    end
    -- Forget carriers networks haven't named lately, whatever we're doing.
    for carrier, networks in pairs(self.carriers) do
        for network, heard in pairs(networks) do
            if now - heard > CARRIER_MEMORY then
                networks[network] = nil
            elseif not scanning and self:listens_for(network) and self:band_allowed(carrier) then
                wanted[carrier] = true
            end
        end
        if next(networks) == nil then self.carriers[carrier] = nil end
    end
    if scanning then
        -- Every carrier of the bands we may use.
        for _, channel in ipairs(bands.beacon_channels()) do
            if self:band_allowed(channel) then wanted[channel] = true end
        end
    end
    local second = self.state == "attached" and self.here.second or nil
    for _, cell in ipairs { self.cell or -1, second and second.cell or -1 } do
        local uplink = self.uplinks[cell]
        if uplink then wanted[bands.carrier_of(uplink)] = true end
    end
    if self.state == "attached" and self.here.dl then wanted[self.here.dl] = true end
    if second and second.dl then wanted[second.dl] = true end
    -- A channel another interface on the modem has (a link of its own, put there by hand) is that one's: we can't
    -- hear cells there on this modem.
    local interface = self.stack.interfaces[INTERFACE]
    for channel in pairs(wanted) do
        local other = self.stack:listener(self.modem, channel)
        if other and other ~= interface then wanted[channel] = nil end
    end

    local changed = false
    for channel in pairs(wanted) do
        if not self.listening[channel] then changed = true end
    end
    for channel in pairs(self.listening) do
        if not wanted[channel] then changed = true end
    end
    if not changed or not self.stack.interfaces[INTERFACE] then return end
    local list = {}
    for channel in pairs(wanted) do list[#list + 1] = channel end
    table.sort(list)
    self.stack:set_listening(INTERFACE, list)
    self.listening = wanted
    self.stack.interfaces[INTERFACE].reply = self.here.dl or list[1] or 0
end

--- Listen on every carrier for a few seconds from now, if we're camped and not doing so already: for cells we may not
-- be listening for, such as those of a network to activate on, or for the monitor.
function Phone:rescan()
    if camps(self.state) and self.stack.clock() - self.last_scan < SCAN_PERIOD then
        self.last_scan = self.stack.clock() - SCAN_PERIOD
        self:update_listening()
    end
end

-- Whether we've listened on every carrier long enough, lately, to have heard every cell around.
function Phone:heard_everywhere(now)
    if self.scan_since then return now - self.scan_since >= SCAN_TIME end
    return self.scan_ended ~= nil and now - self.scan_ended <= SCAN_WINDOW
end

--[[- Our cell gave us a downlink channel of our own: listen there, and tell it we are, so it sends our frames there.

@tparam table here The state's table, or the second cell's (see `Phone:accepted`).
@tparam number channel The channel.
]]
function Phone:set_downlink(here, channel)
    local carrier = here.cell and self.uplinks[here.cell] and bands.carrier_of(self.uplinks[here.cell])
    local downlink = carrier and bands.carrier(carrier)
    if not common.is_id(channel) or not downlink or channel < downlink.downlink[1] or channel > downlink.downlink[2] then
        return
    end
    if here.dl ~= channel then
        here.dl = channel
        self:update_listening()
    end
    if here.sealer then self:tell(here, {}) end
end

--[[ Go into a state. The phone is in one at a time: `inactive`, `activating`, `searching`, `attaching`, `attached` or
`rejected`. Each has a table of what belongs to it (`here`), which is made on entering and dropped on leaving, so
nothing of an attach which is over can be read by the next; anything which waits (a timer) checks that the table is
still the phone's before it acts.

A search (`search`) lasts from losing service (or starting, or being activated) until the phone is attached again,
through every attach which doesn't work: it keeps when it started, how long to wait before trying again, and why the
last attach was refused, if it was.

The phone's `cell`, `via` (the network it uses the cell through) and `rejected` say what it's doing, for whoever looks:
nothing here decides by them.
]]
function Phone:enter(state, here)
    local old = self.state
    here = here or {}
    self.state, self.here = state, here
    if state == "searching" then
        self.search = self.search or { since = self.stack.clock(), retry = 2 }
    elseif state ~= "attaching" and state ~= "rejected" then
        self.search = nil
    end
    self.cell, self.via = here.cell, here.via
    self.rejected = self.search and self.search.rejected or nil
    -- Searching (or activating) listened on every carrier already: the next listen on every carrier can wait.
    if camps(state) and not camps(old) then self.last_scan = self.stack.clock() end
    self:update_listening()
    if old == state then return end
    if state == "attached" then
        self:event("attached", { cell = here.cell, roaming = self:roaming() and here.via or nil })
    elseif state == "rejected" then
        self:event("rejected", { reason = self.rejected })
    end
    self.on_change(self)
end

-- Remember something which happened, for the cell program's monitor.
function Phone:event(kind, details)
    local event = { kind = kind, time = self.epoch() }
    for k, v in pairs(details) do event[k] = v end
    self.events[#self.events + 1] = event
    if #self.events > MAX_EVENTS then table.remove(self.events, 1) end
end

-- Whether one cell is less worth remembering than another: one whose system information never checked out is worth
-- less than one whose did, and otherwise the weaker is.
local function worse(a_checked, a_signal, b_checked, b_signal)
    if a_checked ~= b_checked then return b_checked end
    return a_signal < b_signal
end

--[[ Remember a cell we heard, of any network (or of several: a cell may be shared), and average its signal. Whether its
system information checked out is only known for networks whose keys we have: if any network's part did (`checked`),
the cell is believed only when what it sends checks out, from now on (see `radio`). What we heard of it before, which
anyone could have sent, is forgotten.
]]
function Phone:hear(src, message, signal, networks, distance, checked)
    local now = self.stack.clock()
    local cell = self.heard[src]
    if cell and checked and not cell.checked then
        cell = { samples = {}, networks = {} }
        self.heard[src] = cell
    elseif not cell then
        -- Anyone can send system information, as from as many cells as they like. When there's no room, the cell least
        -- worth remembering makes way for one worth more, so the cells remembered are the ones most worth using, and
        -- made-up ones never push out those which checked out.
        local count, weakest, weakest_checked, weakest_signal = 0, nil, nil, nil
        for id, other in pairs(self.heard) do
            if now - other.heard > FORGET and id ~= self.cell then
                self.heard[id] = nil
            else
                count = count + 1
                local strength = now - other.heard > silence(other) and -math.huge or other.signal
                local other_checked = other.checked == true
                if id ~= self.cell and (not weakest or worse(other_checked, strength, weakest_checked, weakest_signal)) then
                    weakest, weakest_checked, weakest_signal = id, other_checked, strength
                end
            end
        end
        if count >= MAX_HEARD then
            local strength = type(signal) == "number" and signal or -50
            if not weakest or not worse(weakest_checked, weakest_signal, checked == true, strength) then return end
            self.heard[weakest] = nil
        end
        cell = { samples = {}, networks = {} }
        self.heard[src] = cell
    end
    if checked then cell.checked = true end
    self:notice_movement(cell, distance, now)
    self:sample(cell, signal, now)
    cell.area = type(message.area) == "number" and message.area or nil
    cell.load = type(message.load) == "number" and message.load or nil
    -- Where the cell says it is, and how far away it was, to work out where we are. A cell which moved (or another with
    -- its ID) starts again.
    local pos = message.pos
    if not (cell.pos and pos and cell.pos[1] == pos[1] and cell.pos[2] == pos[2] and cell.pos[3] == pos[3]) then
        cell.track, cell.distance = nil, nil
    end
    cell.interval, cell.ul, cell.pos, cell.service = message.interval, message.ul, pos, message.service
    -- Its site's name, for people to read: anyone may say any.
    cell.name = message.name
    if pos then self:measured(cell, distance, now) end
    -- Each network the cell names, now. One it stops naming (it lost that network's core) goes quiet, and is soon
    -- forgotten.
    for name, entry in pairs(cell.networks) do
        if now - entry.heard > silence(cell) then cell.networks[name] = nil end
    end
    -- How to reach the cell, which it may change when it starts again.
    self.uplinks[src] = message.ul
    local carrier = bands.carrier_of(message.ul)
    for _, entry in ipairs(networks) do
        cell.networks[entry.network] = { heard = now, verified = entry.verified, path = entry.path, cert = entry.cert }
        -- Where to listen for the network's cells, once attached. A network's own cells may only claim carriers for
        -- it if they check out (or we can't check them at all).
        if entry.verified ~= false then
            for _, named in ipairs(entry.carriers or {}) do self:heard_carrier(named, entry.network, now) end
            self:heard_carrier(carrier, entry.network, now)
        end
    end
end

--[[ Whether we're on the move, from how far away a cell is (`distance`, as the modem said, if it did): note when it's not
where it was when we last noted how far away it was. ]]
function Phone:notice_movement(cell, distance, now)
    if type(distance) ~= "number" or distance ~= distance then return end
    if not cell.was_at then
        cell.was_at = distance
    elseif math.abs(distance - cell.was_at) >= MOVED then
        local moving = self:moving()
        cell.was_at, self.moved_at = distance, now
        -- Look closer from now on, rather than once the second's over.
        if not moving and self.state == "attached" then
            self.stack:cancel(self.timer)
            self.timer = self.stack:schedule(QUICK_INTERVAL, function() self:measure() end)
        end
    end
end

--- Whether we've been on the move lately.
--
-- @treturn boolean Whether we have.
function Phone:moving()
    return self.stack.clock() - self.moved_at < MOVING_TIME
end

-- Average a cell's last few signals, so one strong or weak broadcast doesn't move us. On the move, only the last counts:
-- those before it were from somewhere else.
function Phone:sample(cell, signal, now)
    table.insert(cell.samples, type(signal) == "number" and signal or -50)
    local most = self:moving() and 1 or SAMPLES
    while #cell.samples > most do table.remove(cell.samples, 1) end
    local total = 0
    for _, value in ipairs(cell.samples) do total = total + value end
    cell.signal, cell.heard = total / #cell.samples, now
end

-- How far away a cell which says where it is was, now (`distance`, as the modem said, if it did).
function Phone:measured(cell, distance, now)
    -- A modem says how far away the sender was, unless it's in another dimension: never anything odd, but take no
    -- chances with what we'll work out where we are from.
    if type(distance) ~= "number" or distance ~= distance or distance < 0 or distance > 2 ^ 31 then return end
    local track = cell.track or {}
    cell.track = track
    local last = track[#track]
    if last and now - last.at < TRACK_SPACING then return end
    track[#track + 1] = { distance = distance, at = now }
    while #track > 1 and (#track > TRACK_SAMPLES or now - track[1].at > TRACK_WINDOW) do table.remove(track, 1) end
    cell.distance = distance
end

-- A network was heard naming a carrier, or using it.
function Phone:heard_carrier(carrier, network, now)
    local networks = self.carriers[carrier]
    if not networks then
        networks = {}
        self.carriers[carrier] = networks
    end
    -- With as many as we remember, the one heard longest ago makes way. A network's real cells name its carriers every
    -- few seconds, so it's soon back.
    if networks[network] == nil then
        local count, oldest = 0, nil
        for name, heard in pairs(networks) do
            count = count + 1
            if not oldest or heard < networks[oldest] then oldest = name end
        end
        if count >= MAX_CARRIER_NETWORKS then networks[oldest] = nil end
    end
    networks[network] = now
end

function Phone:to_cell(cell, message)
    self.stack:send_frame(self.interface, cell, common.FRAME, message)
end

-- Whether a cell's backhaul (to one network's core) goes through this computer: it's a relay, and this phone is its
-- way to the core. Using it would be a loop.
function Phone:behind_us(path)
    for _, relay in ipairs(path or {}) do
        if relay == self.stack.id then return true end
    end
    return false
end

-- Whether a cell's path to a network's core is fit for us: not through us, nor too long for a relay's phone.
function Phone:path_ok(path)
    return not self:behind_us(path) and not (self.relay() and #(path or {}) >= common.MAX_PATH)
end

-- Whether we may use a cell through one of its networks: we can hear it serve that network, it isn't behind us, and
-- it's a network we may use.
function Phone:usable(id, cell, network, now)
    local entry = cell.networks[network]
    return entry ~= nil and not entry.unverified and now - entry.heard <= silence(cell) and cell.signal >= NO_SERVICE
        and self:path_ok(entry.path)
        and (self.selection == nil or network == self.selection)
        and (network == self.operator.network or self.partners[network] ~= nil)
        -- A relay's phone and cell share its computer.
        and id ~= self.stack.id
        -- And it's a cell we may use, if we were told which we may.
        and self:permits(id)
end

-- Whether an attach through a cell got no answer lately: it may not hear us.
function Phone:failed_lately(id, now)
    local failed = self.failed:get(id)
    if not failed then return false end
    local time = self:moving() and MOVING_FAILED_TIME or math.min(FAILED_TIME * 2 ^ (failed.count - 1), MAX_FAILED_TIME)
    return now - failed.time < time
end

-- Whether a network is ours, or one we treat as ours.
function Phone:home_class(network)
    return network == self.operator.network or self.equivalent[network] == true
end

--[[ Whether one way to use a cell is better than another: cells which didn't answer lately last (`tier`), then by
what its network is to us and whether it only carries messages (`order`); then, if both are strong enough, the higher
band (`rank`); then the stronger, then our own network before one we treat as home, and otherwise the one first by
network and cell.
]]
local function before(a, b)
    local a_failed, b_failed = a.tier == FAILED, b.tier == FAILED
    if a_failed ~= b_failed then return b_failed end
    if a.order ~= b.order then return a.order < b.order end
    if a.rank ~= b.rank and a.signal >= BAND_THRESHOLD and b.signal >= BAND_THRESHOLD then return a.rank > b.rank end
    if a.signal ~= b.signal then return a.signal > b.signal end
    if a.own ~= b.own then return a.own end
    if a.network ~= b.network then return a.network < b.network end
    return a.id < b.id
end

--[[ The best way to use a cell we hear now, of those `fits` allows (any, without it): each cell, through each network
it serves which we may use. With `others`, through networks we don't know to carry us too (neither ours nor a
partner's), leaving out those which turned us away lately, unless we've been told to use one.

Each way is `{ id, network, signal, class, tier, own, rank, sms, order }`, and [`before`] says which is better. Attaching, going home and
being handed over each take the best of those they may use.
]]
function Phone:best(now, fits, others)
    local own = self.operator.network
    -- Each way in turn, in `choice`; the best so far is kept, and its table used for the next.
    local found, choice = nil, {}
    local function consider(id, network, signal, class, tier)
        choice.id, choice.network, choice.signal, choice.class, choice.tier = id, network, signal, class, tier
        choice.own, choice.rank = network == own, band_rank(self.cells[id] or self.heard[id])
        -- Whether it only carries messages, as its system information says: checked, for cells we may use.
        local cell = self.cells[id] or self.heard[id]
        choice.sms = cell ~= nil and cell.service == "sms"
        choice.order = order_of(class, choice.sms)
        if (not fits or fits(choice)) and (not found or before(choice, found)) then found, choice = choice, found or {} end
    end

    for id, cell in pairs(self.cells) do
        for name in pairs(cell.networks) do
            if self:usable(id, cell, name, now) then
                local class = self:home_class(name) and HOME or PARTNER
                consider(id, name, cell.signal, class, self:failed_lately(id, now) and FAILED or class)
            end
        end
    end

    -- Networks we don't know only come before cells which didn't answer lately, and other networks' cells which only
    -- carry messages, so they're only worth looking for when there's nothing better.
    if not others or (found and found.tier ~= FAILED and found.order < OTHER) then return found end
    local chosen = self.selection
    for id, cell in pairs(self.heard) do
        -- (Never one of this computer's own cells: a computer may run several, whose IDs give the computer's.)
        if now - cell.heard <= silence(cell) and cell.signal >= NO_SERVICE and common.site_of(id) ~= self.stack.id
            and self:permits(id) then
            for name, entry in pairs(cell.networks) do
                if name ~= own and not self.partners[name] and (chosen == nil or name == chosen)
                    and (chosen ~= nil or not self.forbidden:get(name))
                    and now - entry.heard <= silence(cell) and self:path_ok(entry.path) then
                    consider(id, name, cell.signal, OTHER, OTHER)
                end
            end
        end
    end
    return found
end

--- Whether the network we're attached through is another network, which we don't treat as home.
--
-- @treturn boolean Whether we're roaming.
function Phone:roaming()
    return self.state == "attached" and self.operator ~= nil and self.via ~= nil and not self:home_class(self.via)
end

--[[- Use one network only, or go back to choosing.

@tparam[opt] string network The network's name, or `nil` to choose: our own when we can hear it, else a partner's. It
may be a network we don't know has an agreement with ours: we try it.
]]
function Phone:select(network)
    if self.selection == network then return end
    self.selection = network
    if self.state == "attached" then self.here.home_since = nil end
    if not self.operator then return end
    -- If we're on a network we may no longer use, or attaching to one, look again.
    local state = self.state
    if (state == "attached" or state == "attaching") and network and self.via ~= network then
        if state == "attached" then self:event("lost", { cell = self.cell }) end
        self:enter("searching")
        self:attach()
    elseif state == "searching" or state == "rejected" then
        self:enter("searching")
        self:attach()
    end
end

-- What each state does with what comes from its cell (or says it does), by state, then by `op`. Each is given the
-- state's table.
local from_cell = { activating = {}, attaching = {}, attached = {} }

function Phone:radio(src, message, signal, distance)
    if type(message) ~= "table" then return end
    local op = message.op

    if op == "sib" then
        -- A cell newer than we are may say things we can't read, and while there's nothing else, that's worth knowing.
        if common.is_newer(message.v) then self.newer_heard = self.stack.clock() end
        -- Names are shown to people, so only take ones a network could have.
        local entries = common.sib_networks(message, src)
        if not entries then return end
        -- Cells of other networks (or of any network, before we're activated) can't be checked, but we can see what's
        -- around. A cell which claims to serve ours, or a partner's, but doesn't, may be a fake.
        local now, epoch, networks, checked = self.stack.clock(), self.epoch(), {}, false
        for i, entry in ipairs(entries) do
            local name = entry.network
            local signing = self.operator and (name == self.operator.network and self.operator.signing or self.partners[name])
            -- A network we know by another name, which its operator has renamed: its cells are certified with the
            -- key we know, under a name we don't.
            local was
            if self.operator and not signing then signing, was = self:issuer_known(entry.cert) end
            local verified
            if signing then
                local ok, expires = common.check_sib(self.crypto, message, entry, {
                    network = name, signing = signing, now = epoch, sender = src, certificates = self.certificates,
                })
                verified = ok == true
                local newest = self.newest[signing] or 0
                if verified and was then
                    -- Only a certificate newer than any we've seen says so: an older one is from before the network
                    -- had the name we know, and that cell isn't one to use.
                    if expires > newest then
                        self.newest[signing] = expires
                        self:network_renamed(was, name)
                    else
                        verified = nil
                    end
                elseif verified and expires > newest then
                    self.newest[signing] = expires
                end
            end
            if verified then checked = true end
            -- The certificate is kept, unchecked, for activating: it says which operator the cell claims to be of.
            networks[i] = {
                network = name, verified = verified, path = entry.path, carriers = entry.carriers,
                cert = type(entry.cert) == "string" and entry.cert or nil,
                -- The network's time zone, which only counts if it checked out: anyone could say any.
                tz = verified and common.is_time_zone(entry.tz) and entry.tz or nil,
            }
        end
        -- Anyone can send system information with a real cell's ID, saying it's somewhere else, on another channel, sent
        -- less often, or another network's cell. So a cell whose system information checked out is believed only when
        -- what it sends does, for as long as we remember it: a real cell of ours names our network (or a partner's) in
        -- all it sends. One which stops serving every network we can check is heard again once we've forgotten it.
        local remembered = self.heard[src]
        if remembered and remembered.checked and not checked then return end
        self:hear(src, message, signal, networks, distance, checked)

        -- The networks we may use the cell through: those whose part checked out, and one we're trying (or using)
        -- before we can check it.
        local cell, used = self.cells[src], false
        for _, network in ipairs(networks) do
            local known = cell and cell.networks[network.network]
            if network.verified or (network.verified == nil and known and known.unverified) then
                if not cell then
                    cell = { samples = {}, networks = {} }
                    self.cells[src] = cell
                end
                cell.networks[network.network] = {
                    heard = now, path = network.path, unverified = not network.verified or nil, tz = network.tz,
                }
                used = true
            end
        end
        if used then
            self:sample(cell, signal, now)
            cell.area, cell.interval, cell.ul, cell.service = message.area, message.interval, message.ul, message.service
            cell.version = type(message.v) == "number" and message.v or 0
            -- On the move, a cell which didn't take us a moment ago may do now.
            if self.state == "attached" and self:moving() then self.here.tried[src] = nil end
        end
        if self.state == "searching" then
            self:attach()
        elseif self.state == "attached" and self.here.fading and self:moving() then
            -- It may be ours, back again, or one which could take us: there's no time to lose.
            self:check(self.here)
        end
        return
    end

    -- The answer from a cell we asked to take us. A refusal says our network doesn't know us, so we attach again: but
    -- anyone can send one, so the real answer still counts if it comes soon.
    local ask = self.state == "attached" and self.here.asked[src]
    if ask then
        if op == "accept" then return self:accepted(self.here, ask, message, signal, distance) end
        if op == "reject" then
            local here = self.here
            self.stack:schedule(REJECT_GRACE, function()
                if self.here == here and here.asked[src] == ask and (here.fading or here.unknown) then self:forgotten(here) end
            end)
            return
        end
    end

    -- Everything else comes from the cell we're activating or attaching through, or attached to: or says it does. Until
    -- a message has been opened with a key only our cell has, it may be from anyone, and mustn't spoil anything.
    local handlers, here = from_cell[self.state], self.here
    local handle = handlers and handlers[op]
    -- While we use two cells, each has a table of its own, with what belongs to it under the same names.
    local second = self.state == "attached" and here.second
    if second and src == second.cell then here = second end
    if handle and src == here.cell then handle(self, here, message, signal, distance) end
end

-- The DNS servers and domain our network gives us, if what it says makes sense: nil if it gives neither.
local function read_dns(servers, domain)
    servers = common.read_dns(servers)
    domain = common.is_domain(domain) and domain or nil
    if not servers and not domain then return nil end
    return { servers = servers, domain = domain }
end

function from_cell.attaching.attach_reply(self, here, message)
    if not here.handshake then return end
    local handshake = here.handshake:clone()
    local payload = handshake:read(message.handshake)
    local info = payload and codec.decode(payload)
    if type(info) ~= "table" then return end
    if common.is_newer(info.v) then self.newer_heard = self.stack.clock() end
    here.core_version = type(info.v) == "number" and info.v or 0
    self.subscriber = { id = info.id, number = info.number }
    -- Our network says what it's called. If that's not what we attached as, it was renamed while we were away (and
    -- we're roaming, or we'd have heard from its cells): it's called that from now on.
    if common.is_network(info.network) and info.network ~= self.operator.network and not self.partners[info.network] then
        self:network_renamed(self.operator.network, info.network)
    end
    -- A network of our own, behind this computer, which our network routes to us: a range of its addresses, or a
    -- subnet which isn't its own. It's for whoever set this computer up as a router to use: we only say what it is.
    local routed = info.routed
    if type(routed) == "table" and (routed.kind == "range" or routed.kind == "subnet") and type(routed.network) == "string"
        and #routed.network <= 18 and routed.network:find("^%d+%.%d+%.%d+%.%d+/%d+$") then
        self.subscriber.routed = { kind = routed.kind, network = routed.network }
    end
    -- The DNS servers and domain our network gives us, to look names up with.
    self.subscriber.dns = read_dns(info.dns, info.domain)
    -- Other networks' phones reach ours at our network's number prefix followed by our number.
    if type(info.numbers) == "string" and #info.numbers <= 8 and info.numbers:find("^%d+$") and type(info.number) == "string" then
        self.subscriber.full = info.numbers .. info.number
    end
    self:set_partners(info.partners)
    local send = handshake:split()
    here.secret, here.handshake = handshake.ck, nil
    self:to_cell(here.cell, { op = "attach_complete", via = here.via, data = send:encrypt(codec.encode({ complete = true })) })
end

function from_cell.attaching.accept(self, here, message)
    if not here.secret then return end
    local key = common.cell_key(self.crypto, here.secret, here.cell)
    local sealer = common.new_sealer(self.crypto, key, common.UPLINK, common.DOWNLINK, self.epoch)
    local value, sealed_at = sealer:open(message.sealed)
    if type(value) ~= "table" or type(value.address) ~= "number" or value.address % 1 ~= 0
        or value.address < 1 or value.address >= 0xFFFFFFFF then
        return
    end
    self:set_address(value.address)
    self.failed:remove(here.cell)
    local downlink = value.dl
    -- What we keep while attached: the cell, the version it speaks and the key we share with it; whether it still knows
    -- us (`last_heard`, `last_check`, `unanswered`, `fast_check`, `unknown`, and when we last asked whether it's there,
    -- `probed` and `last_probe`), and whether it knows we've arrived, after a handover (`confirming`); a cell to be handed
    -- over to (`candidate`); how long our own network has been stronger (`home_since`); the cells we asked to take us,
    -- the last of them while it may still answer, those not to ask again for now, and which ask was last taken (`asked`,
    -- `asking`, `tried` and `taken`); the keys we share with cells we used or asked lately (`sealers`); and a second cell
    -- we use at once with it (`second`), which has its own of what belongs to a cell (LINK_FIELDS), and since when we've
    -- used these two, or only the one (`links_at`).
    self:enter("attached", {
        cell = here.cell, via = here.via, secret = here.secret, sealer = sealer, core_version = here.core_version,
        version = self:version_of(here.cell),
        last_heard = self.stack.clock(), last_check = 0, unanswered = 0, fast_check = false,
        asked = {}, tried = {}, taken = 0, sealers = recent.new(MAX_SEALERS, SEALER_TIME, self.stack.clock),
    })
    self:set_downlink(self.here, downlink)
    self:send_waiting()
    self:service_back(self.here)
    -- Anything our network sends us from now on we'd ask for again, if we lose the cell before we've had anything else.
    -- (Not before: we ask for what was sent while we had no cell, above.)
    self.downlink_since = common.counter_time(sealed_at)
end

function from_cell.attaching.reject(self, here, message)
    if here.secret or here.refusal then return end
    -- Anyone can send this, so the real answer still counts if it comes soon.
    here.refusal = type(message.reason) == "string" and message.reason:sub(1, 100) or "Rejected"
    self.stack:schedule(REJECT_GRACE, function()
        if self.here == here and not here.secret then self:give_up(here, here.refusal) end
    end)
end

function from_cell.attached.data(self, here, message, signal, distance)
    local value, sealed_at = here.sealer:open(message.sealed)
    if type(value) ~= "table" then return end
    -- When our cell sent the last thing we had from it: anything our network sent us after that may need sending
    -- again, if we lose the cell (see `service_back`).
    self.downlink_since = math.max(self.downlink_since or 0, common.counter_time(sealed_at))
    self:heard_from_cell(here, signal, distance)
    -- Our cell says which downlink channel is ours (after a handover, or when we asked whether it knows us).
    if value.dl ~= nil and value.dl ~= here.dl then self:set_downlink(here, value.dl) end
    local packet = type(value.p) == "string" and codec.decode(value.p)
    if type(packet) == "table" then
        self.received_at = self.stack.clock()
        -- It comes through both our cells, if we use two; and again, if we asked for what we may have missed.
        if not self.came(value.n) then self.stack:inject("cell", packet) end
    elseif type(value.pong) == "number" then
        -- We said when we asked: see how long it took.
        self:answered(self.stack.clock() - value.pong)
    elseif type(value.sms) == "table" and common.is_id(value.sms.id) and type(value.sms.from) == "string"
        and type(value.sms.text) == "string" then
        -- Say we have it, even if we've seen it before (our last acknowledgement may have been lost).
        local id = value.sms.id
        self:tell(here, { sms_ack = id })
        if not self.seen_messages:get(id) then
            self.seen_messages:add(id)
            self.on_message(value.sms.from:sub(1, 32), value.sms.text:sub(1, 1000))
        end
    elseif type(value.dns) == "table" then
        -- Our network changed the DNS servers and domain it gives us.
        if self.subscriber then self.subscriber.dns = read_dns(value.dns.servers, value.dns.domain) end
    elseif type(value.sms_sent) == "table" then
        -- The network has one of our messages (or won't take it).
        local reply = value.sms_sent
        for i, waiting in ipairs(self.outbox) do
            if waiting.id == reply.id then
                table.remove(self.outbox, i)
                local ok = reply.ok == true
                self.on_sent(waiting.id, ok, not ok and (type(reply.error) == "string" and reply.error:sub(1, 100) or "Not sent") or nil)
                break
            end
        end
    end
    -- On the move, one of our cells being back matters at once, rather than when we next look.
    if self.here.fading and self:moving() then self:check(self.here) end
end

function from_cell.attached.handover(self, here, message, signal)
    if here ~= self.here then return end
    local value = here.sealer:open(message.sealed)
    local target = type(value) == "table" and value.target
    -- Within the network we're on, to a cell which serves it.
    if not common.is_id(target) or not self.cells[target] or target == here.cell
        or not self.cells[target].networks[here.via] or not self:permits(target) then
        return
    end
    self:heard_from_cell(here, signal)
    -- Move to the new cell, with the key we share with it, and say we're there. Our address stays the same. The new
    -- cell gives us a downlink channel of its own when it answers.
    self:event("handover", { from = here.cell, to = target })
    local sealer, now = self:sealer_for(here, target), self.stack.clock()
    self:left(here, here)
    -- (Our network has us there only, once we've arrived.)
    if here.second then self:left(here, here.second) end
    here.second, here.links_at, here.asking = nil, nil, nil
    here.cell, here.candidate, self.cell, here.dl = target, nil, target, nil
    here.version, here.sealer, here.unknown, here.reported = self:version_of(target), sealer, nil, nil
    self:update_listening()
    -- Off a cell which only carries messages, we have a route for packets again at once.
    self:update_route()
    -- The new cell may not hear us the first time, so we say so until it answers.
    self:heard_from_cell(here)
    here.confirming = { tries = 0, last = now }
    here.probed, here.last_probe = now, now
    self:to_cell(target, { op = "confirm", sealed = here.sealer:seal({ confirm = true }) })
    self.on_change(self)
end

function from_cell.attached.unknown(self, here)
    -- The cell says it doesn't know us (or someone says so for it): find out. On the move, have another take its place, or
    -- ask it to take us again, as our network may know us still: it may have had us go elsewhere, and we never heard.
    local now = self.stack.clock()
    here.unknown = here.unknown or now
    if self:moving() and self.here.second then self:check(self.here) end
    -- (Either may be our first by now.)
    here = self.here
    if self.state ~= "attached" or not here.unknown then return end
    if self:moving() and self:can_resume(here) and not here.fading and not self:asking(here, now) then
        self:resume(here, here.cell, now)
    end
    if here.fast_check then return end
    here.fast_check, here.unanswered, here.last_check = true, 0, -math.huge
end

function from_cell.activating.activate_reply(self, here, message)
    local handshake = here.handshake:clone()
    if not handshake:read(message.handshake) then return end
    local finish = handshake:write(codec.encode({ v = common.VERSION }))
    if not finish then return end
    here.handshake, here.finished = handshake, true
    self:to_cell(here.cell, { op = "activate_finish", via = here.via, handshake = finish })
end

function from_cell.activating.activate_accept(self, here, message)
    if not here.finished then return end
    local _, receive = here.handshake:split()
    local plaintext = type(message.data) == "string" and receive:decrypt(message.data)
    local info = plaintext and codec.decode(plaintext)
    -- Only someone who knew the code could have sent something which decrypts, so these keys are the operator's.
    if type(info) ~= "table" then return end
    if type(info.network) ~= "string" or type(info.key) ~= "string" or #info.key ~= 32
        or type(info.signing) ~= "string" or #info.signing ~= 32 then
        return self:activation_failed("The network's answer was garbled")
    end
    self.operator = { network = info.network, key = info.key, signing = info.signing }
    self.subscriber = { id = info.id, number = info.number }
    self:event("activated", { network = info.network })
    self.on_activated(info)
    self.started = self.stack.clock()
    -- Which networks we may use (or treat as home), so we can use them at once: a network may have no cells.
    self:set_partners(info.partners)
    self:enter("searching")
    self:attach()
end

function from_cell.activating.reject(self, here, message)
    if here.finished or here.refusal then return end
    -- Another network's cell, whose core doesn't carry our network's phones: try the next. Anyone can send this, so
    -- the real answer still counts if it comes soon.
    here.refusal = type(message.reason) == "string" and message.reason:sub(1, 100) or "Rejected"
    self.stack:schedule(REJECT_GRACE, function()
        if self.here == here and not here.finished then self:activation_over(here) end
    end)
end

-- The operator whose key certified a cell, if we know it by another name than the cell gives: our own network's, or a
-- partner's. Returns the key, and the name we know its network by.
function Phone:issuer_known(bytes)
    if type(bytes) ~= "string" then return nil end
    local issuers = self.issuers
    local issuer = issuers.by_cert[bytes]
    if issuer == nil then
        local cert = certificate.decode(bytes)
        issuer = cert and cert.issuer or false
        -- Only so many: anyone can send certificates.
        if issuers.count >= MAX_ISSUERS then issuers.by_cert, issuers.count = {}, 0 end
        issuers.by_cert[bytes], issuers.count = issuer, issuers.count + 1
    end
    if not issuer then return nil end
    if issuer == self.operator.signing then return issuer, self.operator.network end
    for network, signing in pairs(self.partners) do
        if signing == issuer then return signing, network end
    end
    return nil
end

--[[- A network we know has a new name: ours, or one we may roam on. Its operator's key says so (on its cells'
certificates), or our own network did as we attached. Everything we know of it goes by the new name from now on, and
whoever keeps what we know is told.

@tparam string was The name we knew it by.
@tparam string name The name it has now.
]]
function Phone:network_renamed(was, name)
    if was == name or name == self.operator.network or self.partners[name] then return end
    if was == self.operator.network then
        self.operator.network = name
        self.on_renamed(name, self.newest[self.operator.signing], was)
    elseif self.partners[was] then
        self.partners[name], self.partners[was] = self.partners[was], nil
        self.equivalent[name], self.equivalent[was] = self.equivalent[was], nil
        self.on_partners(self.partners, self.equivalent)
    else
        return
    end
    if self.selection == was then self.selection = name end
    self.forbidden:remove(name)
    -- What its cells said under the old name is no use: they say the new one now.
    for id, cell in pairs(self.cells) do
        cell.networks[was] = nil
        if next(cell.networks) == nil and not (self.here and self.here.cell == id) then self.cells[id] = nil end
    end
    self:event("renamed", { from = was, to = name })
    self.on_change(self)
end

-- Our operator says which other networks we may use (and which we treat as home), each time we attach.
function Phone:set_partners(list)
    if type(list) ~= "table" then return end
    local partners, equivalent, count, changed = {}, {}, 0, false
    for _, partner in ipairs(list) do
        if count < MAX_PARTNERS and type(partner) == "table" and common.is_network(partner.network)
            and partner.network ~= self.operator.network and type(partner.signing) == "string" and #partner.signing == 32
            and not partners[partner.network] then
            partners[partner.network] = partner.signing
            if partner.home == true then equivalent[partner.network] = true end
            count = count + 1
            if self.partners[partner.network] ~= partner.signing or self.equivalent[partner.network] ~= equivalent[partner.network] then
                changed = true
            end
        end
    end
    for network in pairs(self.partners) do
        if not partners[network] then changed = true end
    end
    if not changed then return end
    self.partners, self.equivalent = partners, equivalent
    -- Cells of networks which are no longer partners can't be used. (Ones of new partners are heard within a second.)
    -- A cell we're trying before we can check it stays: our operator has just answered through it.
    for id, cell in pairs(self.cells) do
        for name, entry in pairs(cell.networks) do
            if name ~= self.operator.network and not partners[name] and not entry.unverified then cell.networks[name] = nil end
        end
        if next(cell.networks) == nil then self.cells[id] = nil end
    end
    for network in pairs(partners) do self.forbidden:remove(network) end
    self.on_partners(partners, equivalent)
end

-- Something came from our cell which only it could have sent: it knows us, and it's still there, however long since we
-- heard its system information. Its signal counts too.
function Phone:heard_from_cell(here, signal, distance)
    local now = self.stack.clock()
    here.last_heard, here.unanswered, here.fast_check, here.confirming, here.unknown = now, 0, false, nil, nil
    here.probed = nil
    local cell = self.cells[here.cell]
    local entry = cell and cell.networks[self.here.via]
    -- And how far away it is, which says where we are between its system information.
    local heard = self.heard[here.cell]
    if heard then self:notice_movement(heard, distance, now) end
    if entry and type(signal) == "number" then
        entry.heard = now
        self:sample(cell, signal, now)
    end
    if heard and heard.pos then self:measured(heard, distance, now) end
end

--[[- Activate with a code from the network's administrator, through a cell of the network.

Two networks may have the same name, and only the one which made the code knows it. So the phone tries the strongest
cell of each operator of that name, as the cells' certificates name them (they can't be checked yet), then the others
(one may not hear the phone), until a network takes the code. Once a network's core has answered, its other cells are
left out: they'd say the same, and each wrong code counts against the code.

Where the network has no cells in range (or none at all, as a full MVNO), it may be reached through another network's
cell, if that network carries its phones: the phone tries every network's cells the same way, until one passes it on.

@tparam string network The network's name.
@tparam string code The activation code.
@treturn[1] true If activation started. The phone's state becomes `"searching"` once it's done.
@treturn[2] nil If it couldn't start.
@treturn[2] string Why not.
]]
function Phone:activate(network, code)
    local tag, secret = common.parse_code(code)
    if not tag then return nil, "That isn't an activation code" end
    -- Each cell we hear, through each network it serves, with the operator its certificate for that network names: a
    -- network's cells all name the same one. A cell without a certificate is an operator of its own.
    local now, ways, named = self.stack.clock(), {}, false
    for id, heard in pairs(self.heard) do
        for name, entry in pairs(heard.networks) do
            if now - entry.heard <= silence(heard) and self:permits(id) then
                local cert = certificate.decode(entry.cert)
                ways[#ways + 1] = {
                    id = id, signal = heard.signal, network = name,
                    operator = name .. "\0" .. (cert and cert.issuer or "cell " .. id),
                }
                if name == network then named = true end
            end
        end
    end
    table.sort(ways, function(a, b)
        if a.signal ~= b.signal then return a.signal > b.signal end
        if a.network ~= b.network then return a.network < b.network end
        return a.id < b.id
    end)
    -- Camped, we only listen on the carriers we heard lately: the network's may not be one of them. Listen on every
    -- carrier for a moment, and say so, so we're asked again.
    if not named and not self:heard_everywhere(now) then
        self:rescan()
        return nil, "No cell of " .. network .. " in range"
    end

    -- The network's own cells if we hear any, else every network's: the strongest of each operator, then the others.
    local candidates, others, seen = {}, {}, {}
    for _, way in ipairs(ways) do
        if not named or way.network == network then
            if seen[way.operator] then
                others[#others + 1] = way
            else
                seen[way.operator] = true
                candidates[#candidates + 1] = way
            end
        end
    end
    for _, way in ipairs(others) do candidates[#candidates + 1] = way end
    if not candidates[1] then return nil, "No cell of " .. network .. " in range" end
    for i = #candidates, MAX_ACTIVATION_CELLS + 1, -1 do candidates[i] = nil end

    self.activation_error = nil
    -- The operators whose cores have answered (`answered`), and whether any did (`replied`).
    local activation = {
        network = network, tag = tag, key = common.activation_key(self.crypto, secret), candidates = candidates, next = 1,
        answered = {}, replied = false,
    }
    if not self:try_activation(activation) then return nil, "The SIM can't be used" end
    return true
end

-- Ask the next cell to pass our activation on, or give up if none is left. Cells of an operator whose core has answered
-- are left out. Returns false if the SIM can't be used.
function Phone:try_activation(activation)
    local candidate
    repeat
        candidate = activation.candidates[activation.next]
        activation.next = activation.next + 1
    until not candidate or not activation.answered[candidate.operator]
    if not candidate then
        -- A core which answered, but didn't take the code, says more than one which turned us away.
        self:activation_failed(not activation.replied and activation.refusal or "No answer: check the code")
        return true
    end
    local handshake = noise.new {
        crypto = self.crypto, pattern = "XXpsk3", initiator = true, prologue = ACTIVATE_PROLOGUE .. activation.network,
        static = self.sim, psk = activation.key,
    }
    local message = handshake:write("")
    if not message then return false end
    -- What we keep while activating through one cell: the activation, the cell, the network we asked through and the
    -- operator we take it to be of, and the handshake; then whether we've finished it, and a refusal, which may not be
    -- the real answer.
    local here = {
        activation = activation, cell = candidate.id, via = candidate.network, operator = candidate.operator,
        handshake = handshake,
    }
    self:enter("activating", here)
    self:to_cell(here.cell, {
        op = "activate", network = activation.network, via = here.via, tag = activation.tag, handshake = message,
    })
    -- A core which doesn't know the code doesn't answer (nor does one the cell doesn't reach, or a cell which doesn't
    -- hear us): try the next cell. One which answered has as long again to take the code.
    self.stack:schedule(ATTACH_TIMEOUT, function()
        if self.here == here and not here.finished then self:activation_over(here) end
    end)
    self.stack:schedule(ATTACH_TIMEOUT * 2, function()
        if self.here == here then self:activation_over(here) end
    end)
    return true
end

-- Activating through a cell (`here`) is over, without the code being taken: try the next cell. A core which answered
-- (or something which said it was the core: anyone can) knows the code's first group, so it's the network which made
-- the code, and its other cells are left out.
function Phone:activation_over(here)
    local activation = here.activation
    if here.finished then
        activation.replied = true
        activation.answered[here.operator] = true
    elseif here.refusal then
        activation.refusal = here.refusal
    end
    if not self:try_activation(activation) then self:activation_failed("The SIM can't be used") end
end

function Phone:activation_failed(reason)
    self.activation_error = reason
    self:event("activation_failed", { reason = reason })
    self:enter("inactive")
end

--[[- Whether a message could be sent: a number, and not too long a text.

@param to The number.
@param text The message.
@treturn[1] true If it could.
@treturn[2] nil If it couldn't.
@treturn[2] string Why not.
]]
local function check_message(to, text)
    if type(to) ~= "string" or #to < 1 or #to > 32 then return nil, "Numbers are up to 32 characters" end
    if type(text) ~= "string" or #text > 1000 then return nil, "Messages can be at most 1000 characters" end
    return true
end

--[[- Send a message to another phone, by its number. It's sent until the network says it has it, which then keeps
it until that phone is reachable. Without service, it waits until the phone has some: only tries while it has service
count towards giving up.

@tparam string to The number.
@tparam string text The message, up to 1000 characters.
@tparam[opt] number id The message's ID, for one which was waiting to be sent when the phone last stopped. The network
knows it again if it took it then, so it isn't delivered twice.
@treturn[1] true If it's being sent, or waits to be. `on_sent` is called once the network has it, or if it won't take
it.
@treturn[1] number The message's ID, which `on_sent` is called with.
@treturn[2] nil If it can't be sent.
@treturn[2] string Why not.
]]
function Phone:send_message(to, text, id)
    if not self.operator then return nil, "No SIM" end
    local ok, err = check_message(to, text)
    if not ok then return nil, err end
    if #self.outbox >= MAX_OUTBOX then return nil, "Too many messages are waiting to be sent" end

    if id ~= nil then
        if not common.is_id(id) then return nil, "Expected a message's ID" end
        for _, waiting in ipairs(self.outbox) do
            if waiting.id == id then return nil, "That message is being sent already" end
        end
        -- Messages the phone numbers itself come after it, so none has the same ID.
        if id > self.next_message then self.next_message = id end
    else
        self.next_message = self.next_message + 1
        id = self.next_message
    end
    local waiting = { id = id, to = to, text = text, tries = 0 }
    self.outbox[#self.outbox + 1] = waiting
    if self.state == "attached" then self:send_one(waiting) end
    return true, id
end

-- Send a message, while attached.
function Phone:send_one(waiting)
    waiting.tries, waiting.sent = waiting.tries + 1, self.stack.clock()
    self:tell_all({ sms = { id = waiting.id, to = waiting.to, text = waiting.text } })
end

-- Send the messages the network hasn't said it has, again, while attached: all of them once we have service back, or
-- those which haven't been sent yet or have waited a while. After enough tries, give up on one.
function Phone:send_waiting(only_old)
    local now = self.stack.clock()
    local function due(waiting) return not only_old or not waiting.sent or now - waiting.sent >= MESSAGE_RETRY end
    for i = #self.outbox, 1, -1 do
        local waiting = self.outbox[i]
        if due(waiting) and waiting.tries >= MESSAGE_TRIES then
            table.remove(self.outbox, i)
            self.on_sent(waiting.id, false, "The network didn't answer")
        end
    end
    for _, waiting in ipairs(self.outbox) do
        if due(waiting) then self:send_one(waiting) end
    end
end

-- Start attaching through the best cell: of our own network, else a partner's, else one of another network, which
-- may have an agreement with ours we don't know of yet. Cells which didn't answer lately come last.
function Phone:attach()
    local now, search = self.stack.clock(), self.search
    -- Other networks only once we've searched long enough to have heard every cell around, unless we were told to use
    -- one.
    local scanned = self.selection ~= nil or now - search.since >= SCAN_TIME
    local choice = self:best(now, nil, scanned)
    if not choice then return end
    -- Just started (or activated), we may not have heard our own network's cells yet, only a partner's, or one which
    -- only carries messages. Don't settle for that, and stay there, until we've listened for long enough to hear every
    -- cell around.
    if (choice.tier == PARTNER or choice.sms) and now - self.started < SCAN_TIME then return end

    if choice.class == OTHER then
        -- We can't check its cell's part for that network until (and unless) our operator gives us the network's key,
        -- so go by what we heard.
        local heard, cell = self.heard[choice.id], self.cells[choice.id]
        if not cell then
            -- How often it sends system information, and what it carries, too: a satellite which sends every 10 seconds
            -- mustn't be taken for gone after four, nor given packets it won't carry.
            cell = {
                samples = { table.unpack(heard.samples) }, signal = heard.signal, heard = heard.heard, area = heard.area,
                interval = heard.interval, ul = heard.ul, service = heard.service, networks = {},
            }
            self.cells[choice.id] = cell
        end
        local entry = heard.networks[choice.network]
        cell.networks[choice.network] = { heard = entry.heard, path = entry.path, unverified = true }
    end

    -- What we keep while attaching: the cell and the network we use it through, and the handshake; then the secret it
    -- gave us, and a refusal, which may not be the real answer.
    search.rejected = nil
    local here = { cell = choice.id, via = choice.network }
    here.handshake = noise.new {
        crypto = self.crypto, pattern = "IK", initiator = true, prologue = PROLOGUE .. self.operator.network,
        static = self.sim, remote_static = self.operator.key,
    }
    local message = here.handshake:write(codec.encode({ v = common.VERSION }))
    if not message then return self:give_up(here) end
    self:enter("attaching", here)
    self:to_cell(here.cell, { op = "attach", network = self.operator.network, via = here.via, handshake = message })

    self.stack:schedule(ATTACH_TIMEOUT, function()
        if self.here ~= here then return end
        -- A refusal which nothing else followed was the answer. Otherwise there was none: the cell may not hear us.
        local rejected = not here.secret and here.refusal or nil
        self:give_up(here, rejected, not rejected)
    end)
end

-- Attaching (`here`) didn't work, as it was refused or got no answer: try again later, less often each time. A network
-- we tried without knowing whether it would carry us is left alone for a while, so we try the others (or it again, once
-- its agreement may have changed). A cell which didn't answer is left alone for a while too, while there are others.
function Phone:give_up(here, rejected, unanswered)
    local search = self.search
    local cell = self.cells[here.cell]
    local entry = cell and cell.networks[here.via]
    if entry and entry.unverified then
        self.forbidden:add(here.via)
        cell.networks[here.via] = nil
        if next(cell.networks) == nil then self.cells[here.cell] = nil end
    elseif cell and unanswered then
        local failed = self.failed:get(here.cell) or { count = 0 }
        failed.count, failed.time = failed.count + 1, self.stack.clock()
        self.failed:add(here.cell, failed)
    end
    search.rejected = rejected
    self:enter(rejected and "rejected" or "searching")
    local delay = search.retry
    search.retry = math.min(search.retry * 2, MAX_RETRY)
    self.stack:schedule(delay, function()
        if self.search == search and (self.state == "searching" or self.state == "rejected") then
            self:enter("searching")
            self:attach()
        end
    end)
end

-- Our address: a virtual interface to the cell, and a default route through it.
function Phone:set_address(addr)
    local stack = self.stack
    if not stack.interfaces.cell then
        stack:add_virtual_interface("cell", "cell", function(packet) self:uplink(packet) end)
    end
    if stack.interfaces.cell.address ~= addr then stack:set_address("cell", addr, 32) end
    self.address, self.routed = addr, nil
    self:update_route()
end

--- Whether the cell we use only carries messages, as its system information says.
--
-- @treturn boolean Whether it does.
function Phone:messages_only()
    local cell = self.cell and (self.cells[self.cell] or self.heard[self.cell])
    return cell ~= nil and cell.service == "sms"
end

-- Our default route, through our cell: unless it only carries messages, so programs hear at once that there's no way
-- out, rather than waiting for packets the cell won't carry.
function Phone:update_route()
    if not self.address then return end
    local wanted = not self:messages_only()
    if wanted == self.routed then return end
    self.routed = wanted
    self.stack:remove_routes(function(route) return route.source == "cell" end)
    if wanted then self.stack:add_route { network = 0, prefix = 0, interface = "cell", metric = 5, source = "cell" } end
end

-- Send a packet: a new one, or one we held or sent before, with the `number` it had.
function Phone:uplink(packet, number)
    local here, now = self.here, self.stack.clock()
    if not number then
        number = self.number + 1
        self.number = number
    end
    -- With no cell to send it through for now, hold it until there is.
    if self.state ~= "attached" or here.fading then return self:hold(packet, number) end
    if self:tell_all({ p = codec.encode(packet), n = number }) then
        -- For the status bar's arrows: only packets count, not what we and our cell say to each other.
        self.sent_at = now
    end
    -- Keep it a while: if it turns out our cell was gone already, it's sent again. That takes a cell and core which pass
    -- on its number, so it's not taken twice.
    if self:numbered(here) then
        local sent = self.sent
        sent[#sent + 1] = { packet = packet, number = number, at = now }
        while #sent > MAX_HELD or sent[1] and now - sent[1].at > SENT_TIME do table.remove(sent, 1) end
    end
end

--[[ Tell a cell we use something (`link` is what belongs to it: see `from_cell.attaching.accept`), sealed for it. We
always say which channel we listen on, so the cell sends there even if it had stopped (someone sent an attach in our
name, say); and, once we've used two cells at once, which the other is, in case our network hasn't heard. Gives whether
it was sent. ]]
function Phone:tell(link, value)
    local here = self.here
    value.dl = link.dl
    if here.links_at then
        local other = here
        if link == here then other = here.second end
        value.also, value.links_at, value.first = other and other.cell or false, here.links_at, link == here
    end
    local sealed = link.sealer:seal(value)
    if sealed then self:to_cell(link.cell, { op = "data", sealed = sealed }) end
    return sealed ~= nil
end

-- Tell our cell something, and the second, if we use two.
function Phone:tell_all(value)
    local here = self.here
    local sent = self:tell(here, value)
    return here.second and self:tell(here.second, value) or sent
end

-- Compare our cell with the others, every second: on the move, more often.
function Phone:measure()
    local now = self.stack.clock()
    local quick = self.state == "attached" and self:moving()
    self.timer = self.stack:schedule(quick and QUICK_INTERVAL or MEASURE_INTERVAL, function() self:measure() end)
    -- (Timers come on ticks, so a second's may come a moment early.)
    local second_over = not quick or now - self.last_measure >= MEASURE_INTERVAL - 0.01
    if second_over then
        self.last_measure = now
        self:forget()
        self:update_listening()
    end
    if self.state == "attached" then
        self:update_route()
        self:check(self.here)
    end
    if second_over then self:check_time_zone() end
end

--- The time zone our network says, through the cell we're attached to, if it says one and its system information
-- checked out: in minutes ahead of UTC.
--
-- @treturn number|nil The time zone.
function Phone:network_time_zone()
    if self.state ~= "attached" then return nil end
    local cell = self.cells[self.cell]
    local entry = cell and self.via and cell.networks[self.via]
    return entry and entry.tz
end

--[[ Tell `on_time_zone` the time zone our network says, as a phone hears it from its network: whenever we attach, or
move to another cell, where it says one, and whenever it says another. Where it says none, we say nothing: the phone's
clock stays as it was. ]]
function Phone:check_time_zone()
    local zone = self:network_time_zone()
    local key = zone and ("%s %s %d"):format(tostring(self.cell), tostring(self.via), zone) or nil
    if key == self.time_zone_heard then return end
    self.time_zone_heard = key
    if zone then self.on_time_zone(zone) end
end

-- Forget cells which have been quiet too long, and how to reach cells we no longer know of: anyone can make up cells,
-- as many as they like.
function Phone:forget()
    local now = self.stack.clock()
    local second = self.state == "attached" and self.here.second
    local function used(id) return id == self.cell or second and id == second.cell end
    for id, cell in pairs(self.heard) do
        if now - cell.heard > FORGET and not used(id) then self.heard[id] = nil end
    end
    for id in pairs(self.uplinks) do
        if not self.heard[id] and not self.cells[id] and not used(id) then self.uplinks[id] = nil end
    end
end

-- The version a cell speaks, as its system information says: 0 if it doesn't.
function Phone:version_of(id)
    local cell = self.cells[id]
    return cell and cell.version or 0
end

-- Whether our cell and core pass on the numbers we give packets, so that one which comes twice is only taken once.
function Phone:numbered(here)
    return here.via == self.operator.network and (here.core_version or 0) >= common.LINKS_VERSION
        and here.version >= common.LINKS_VERSION
end

-- Whether another cell may take us without our attaching again: only on our own network, whose core knows us.
function Phone:can_resume(here)
    return here.secret ~= nil and here.via == self.operator.network
end

-- Whether we may use a second cell now: on the move, unless we were told not to, with cells and a core which can. Not a
-- relay, as the way its cell's phones go to the core must be one way; nor with a cell which only carries messages.
function Phone:may_use_two(here)
    return self.two_links and self:moving() and self:can_resume(here) and self:numbered(here) and not self.relay()
        and not self:messages_only()
end

-- When we last heard one of our cells: its system information, or anything it sent us.
function Phone:link_heard(link)
    local cell = self.cells[link.cell]
    local entry = cell and cell.networks[self.here.via]
    return math.max(link.last_heard, entry and entry.heard or 0)
end

-- A cell of ours answered when we asked whether it's there, this many seconds later. The next ones get twice as long:
-- a network which is busy, or far away, takes longer, and isn't gone.
function Phone:answered(time)
    if not (time >= 0 and time <= MAX_PATIENCE * 2) then return end
    self.answer_time = time > self.answer_time and time or self.answer_time + (time - self.answer_time) / 4
end

function Phone:patience()
    return math.min(math.max(MIN_PATIENCE, 2 * self.answer_time), MAX_PATIENCE)
end

-- On the move, ask a cell of ours whether it's there, when we haven't heard it for a moment: every so often, until it's
-- back. The second also when it hasn't said anything to us for longer, as it may have forgotten us (our first is checked
-- for that anyway: see `check`).
function Phone:probe(link, now)
    local heard = self:link_heard(link)
    local wanted = now - heard >= PROBE_AFTER - 0.01 or link ~= self.here and now - link.last_heard >= CHECK_INTERVAL
    if not wanted or now - (link.last_probe or 0) < PROBE_AFTER - 0.01 then return end
    link.last_probe = now
    if not link.probed or link.probed <= heard then link.probed = now end
    -- It says back what we said: when we asked, so we can tell how long it took.
    self:tell(link, { ping = now })
end

-- Whether a cell of ours is gone, for now: it's been quiet too long, or is too faint. On the move, it is if it didn't
-- answer when we asked whether it's there.
function Phone:gone(link, now)
    local here, cell = self.here, self.cells[link.cell]
    local entry = cell and cell.networks[here.via]
    if not entry or cell.signal < NO_SERVICE then return true end
    if now - entry.heard > fade(cell) then return true end
    -- Until we hear it again, it stays gone.
    if link == here and here.fading and entry.heard < here.fading then return true end
    if not self:moving() or cell.service == "sms" then return false end
    local heard, patience = self:link_heard(link), self:patience()
    return link.probed ~= nil and link.probed >= heard and now - link.probed >= patience - 0.01
        and now - heard >= PROBE_AFTER + patience - 0.01
end

--[[ Whether a cell (on a band of this `rank`, with this `signal`) is enough better than another to move to it: up to a
higher band once it's strong enough, with some to spare; down to a lower one only once the other is too weak to stay on.
Otherwise (or on the same band), if it's stronger enough. ]]
local function outdoes(rank, signal, other)
    local other_rank = band_rank(other)
    if rank > other_rank and signal >= BAND_THRESHOLD + HYSTERESIS then return true end
    if rank < other_rank and other.signal >= BAND_THRESHOLD - HYSTERESIS then return false end
    return signal >= other.signal + HYSTERESIS
end

-- Keep the sealer of a cell we're leaving, in case we come back to it soon.
function Phone:left(here, link)
    here.sealers:add(link.cell, link.sealer)
end

-- What seals our messages to a cell: always the same while we may still use it, so no two have the same counter.
function Phone:sealer_for(here, id)
    if here.cell == id then return here.sealer end
    if here.second and here.second.cell == id then return here.second.sealer end
    local sealer = here.sealers:get(id)
    if not sealer then
        local key = common.cell_key(self.crypto, here.secret, id)
        sealer = common.new_sealer(self.crypto, key, common.UPLINK, common.DOWNLINK, self.epoch)
        here.sealers:add(id, sealer)
    end
    return sealer
end

-- Which cells we use has changed: from now on, whatever we send says so, and our network hears.
function Phone:links_changed(here)
    here.links_at = math.max((here.links_at or 0) + 1, common.counter_now(self.epoch))
    self:update_listening()
    self:tell_all({})
end

-- Stop using a second cell.
function Phone:drop_second(here)
    self:left(here, here.second)
    here.second = nil
    self:links_changed(here)
end

-- Our second cell is better than our first, or our first is gone: it's our first from now on, and the other way round.
function Phone:swap(here, now)
    local second = here.second
    self:event("handover", { from = here.cell, to = second.cell })
    -- (If it's gone, we don't go back to it for the signal it had.)
    if self:gone(here, now) and self.cells[here.cell] then self.cells[here.cell].lost = now end
    for _, field in ipairs(LINK_FIELDS) do here[field], second[field] = second[field], here[field] end
    here.candidate, here.reported, self.cell = nil, nil, here.cell
    self:links_changed(here)
    self.on_change(self)
end

-- Look for a second cell to use as well as our own, or for a better one than we have, and ask it to take us too.
function Phone:seek_second(here, now)
    if self:asking(here, now) then return end
    local second = here.second
    local second_cell = second and self.cells[second.cell]
    local lost = not second or not second_cell or second.unknown ~= nil or self:gone(second, now)
    local site = common.site_of(here.cell)
    local second_apart = second ~= nil and common.site_of(second.cell) ~= site
    -- Losing one cell often goes with losing others, behind the same hill. So rather one we've heard since.
    local since = second and lost and self:link_heard(second) or 0
    local function find(apart, heard_since)
        return self:best(now, function(choice)
            local id, cell = choice.id, self.cells[choice.id]
            local entry = cell and cell.networks[choice.network]
            if choice.network ~= here.via or id == here.cell or choice.tier == FAILED or choice.sms or here.tried[id]
                or not entry or now - entry.heard > fade(cell) or choice.signal < NO_SERVICE + RESUME_MARGIN
                or self:version_of(id) < common.LINKS_VERSION then
                return false
            end
            if second and id == second.cell and not second.unknown then return false end
            if entry.heard < heard_since or heard_since > 0 and cell.lost and entry.heard <= cell.lost then return false end
            if apart and common.site_of(id) == site then return false end
            -- One at another site is worth more than a stronger one at our first's: what hides one often hides both.
            return lost or (apart and not second_apart) or outdoes(choice.rank, choice.signal, second_cell)
        end)
    end
    local target = find(true, since) or find(true, 0)
    if not target and (lost or not second_apart) then target = find(false, since) or find(false, 0) end
    if target then self:resume(here, target.id, now, here.cell) end
end

-- While we're on the move: see whether our cells are there, which of them is better, and whether we should have another
-- second cell.
function Phone:check_links(here, now)
    if not here.confirming then self:probe(here, now) end
    if here.second then
        self:probe(here.second, now)
        local second = here.second
        if now - second.last_heard > SECOND_SILENCE then
            self:drop_second(here)
        elseif not second.unknown and not self:gone(second, now) then
            local cell, serving = self.cells[second.cell], self.cells[here.cell]
            if here.unknown or self:gone(here, now) or outdoes(band_rank(cell), cell.signal, serving) then
                self:swap(here, now)
            end
        end
    end
end

-- While attached (`here`): see that our cell is still there, and knows us; whether to go home; and whether another cell
-- is better.
function Phone:check(here)
    local now, moving = self.stack.clock(), self:moving()
    local two = self:may_use_two(here)
    if here.second and not two then self:drop_second(here) end
    if moving and not self:messages_only() then self:check_links(here, now) end
    local serving = self.cells[here.cell]
    local entry = serving and serving.networks[here.via]
    local quiet = entry and now - entry.heard or math.huge
    if here.second then quiet = math.min(quiet, now - self:link_heard(here.second)) end
    if self:gone(here, now) then
        -- Our cell has gone quiet (or faint), as it does behind a hill. It and our network keep us as we were for a while,
        -- so we wait for it to come back, holding our packets, and showing no bars. If another cell of our network will do,
        -- we resume through that at once, rather than attaching again. (A second cell which wasn't gone would be our first.)
        if not here.fading then
            here.fading, here.tried = now, {}
            here.lost_since = math.max(self:link_heard(here), here.second and self:link_heard(here.second) or 0)
            self.on_change(self)
        end
        if self:asking(here, now) then return end
        local target = self:resume_target(here, now)
        if target then return self:resume(here, target.id, now) end

        -- Give up on it once it's been quiet too long: soon, if there's another cell to attach through (resuming there
        -- didn't work), and otherwise only after a longer wait, as there's nowhere else to go. One we still hear, but
        -- too faintly to use, isn't coming back by waiting. On the move, we ask our network's other cells again each time
        -- we hear them, which is quicker than attaching.
        local asks = moving and self:can_resume(here)
        local other = self:best(now, function(choice)
            return choice.id ~= here.cell and not (asks and choice.network == here.via)
        end, true)
        local limit = other and silence(serving) or GRACE
        if quiet > limit or (entry and serving.signal < NO_SERVICE) then
            -- Our cell has gone (or stopped serving our network): attach again through another, keeping our address.
            self:event("lost", { cell = here.cell })
            self:enter("searching")
            if serving then
                serving.networks[here.via] = nil
                if next(serving.networks) == nil then self.cells[here.cell] = nil end
            end
            return self:attach()
        end
        return
    elseif here.fading then
        -- It's back, before we gave up on it. A cell we asked to take us may still answer: our network may have moved
        -- us there already, so we'd go.
        here.fading = nil
        self:service_back(here)
    end

    -- A cell we've moved to may not have heard that we arrived: say so again, until it answers.
    local confirming = here.confirming
    if confirming and now - confirming.last >= (moving and PROBE_AFTER or 1) then
        if not here.probed or here.probed < self:link_heard(here) then here.probed = now end
        if confirming.tries >= CONFIRM_TRIES then return self:forgotten(here) end
        confirming.tries, confirming.last = confirming.tries + 1, now
        self:to_cell(here.cell, { op = "confirm", sealed = here.sealer:seal({ confirm = true }) })
    end

    -- The cell may have forgotten us without going quiet (it restarted, or the core did). When nothing has come from
    -- it for a while, ask. If it doesn't answer several times running, attach again.
    local interval, misses = CHECK_INTERVAL, CHECK_MISSES
    if here.fast_check then interval, misses = FAST_INTERVAL, FAST_MISSES end
    if not confirming and now - here.last_heard >= interval and now - here.last_check >= interval then
        if here.unanswered >= misses then return self:forgotten(here) end
        here.unanswered, here.last_check = here.unanswered + 1, now
        self:tell(here, { ping = now })
    end

    self:send_waiting(true)

    -- Left to choose, move to a better kind of cell for a while: back to our own network (or one we treat as home)
    -- once its best cell has been stronger than ours, or at once if ours serves it too (it's shared); and off a cell
    -- which only carries messages, once one of a network we may use which carries everything will do, however weak
    -- (on our network, a handover does that, below). We attach again, through the better cell, rather than being
    -- handed over, and keep our address. On a network we treat as home, with a cell which carries everything, we stay
    -- until we lose it, as on our own.
    local serving_sms = serving.service == "sms"
    if not self.selection and not confirming then
        local class = self:home_class(here.via) and HOME or self.partners[here.via] and PARTNER or OTHER
        local serving_order = order_of(class, serving_sms)
        local better = serving_order > HOME and self:best(now, function(choice)
            if choice.tier == FAILED or choice.order >= serving_order then return false end
            if serving_sms and not choice.sms then return choice.network ~= here.via end
            return choice.tier == HOME and (choice.signal >= serving.signal + HYSTERESIS or choice.id == here.cell)
        end)
        if better then
            here.home_since = here.home_since or now
            if now - here.home_since >= HOME_TIME then
                self:event(better.tier == HOME and not better.sms and "home" or "service", { from = here.cell })
                self:enter("searching")
                return self:attach()
            end
        else
            here.home_since = nil
        end
    end

    -- Handovers stay within the network we're on, to the best cell which is stronger enough than ours. One which didn't
    -- answer an attach lately comes after any other which will do.
    -- While we may use two cells, one which can be our second becomes that first.
    local target = self:best(now, function(choice)
        if choice.network ~= here.via or choice.id == here.cell then return false end
        if two and self:version_of(choice.id) >= common.LINKS_VERSION then return false end
        -- Not back to one which went quiet, unless we've heard it since; nor, on the move, to one we haven't heard just now.
        local cell = self.cells[choice.id]
        local heard = cell.networks[choice.network].heard
        if cell.lost and heard <= cell.lost or moving and now - heard > fade(cell) then return false end
        -- Off a cell which only carries messages, to one which carries everything, once it will do; never the other
        -- way (once ours goes, we attach again, to the best there is).
        if choice.sms ~= serving_sms then return serving_sms end
        return outdoes(choice.rank, choice.signal, serving)
    end)
    if target then
        local trigger = moving and QUICK_TRIGGER or math.max(TIME_TO_TRIGGER, self.cells[target.id].interval or 0)
        if here.candidate ~= target.id then
            here.candidate, here.candidate_since = target.id, now
        elseif now - here.candidate_since >= trigger - 0.01 and not here.reported then
            here.reported = target.id
            self:tell(here, { target = target.id })
            -- If the handover doesn't happen, ask again later.
            self.stack:schedule(TIME_TO_TRIGGER * 2, function() here.reported = nil end)
        end
    else
        here.candidate = nil
    end
    if two and not here.confirming then self:seek_second(here, now) end
end

-- Our cell (`here`'s) is there, but doesn't answer as a cell which knows us would: attach again, to it or another,
-- keeping our address.
function Phone:forgotten(here)
    self:event("lost", { cell = here.cell })
    self:enter("searching")
    return self:attach()
end

-- The best cell to resume through while ours is silent: one of our own network (whose core knows us), which we hear
-- now, well enough that it hears us too, and haven't tried since ours went quiet. Not one which only carries messages,
-- unless ours did: a handover never goes there either.
function Phone:resume_target(here, now)
    local moving = self:moving()
    if not self:can_resume(here) or (here.confirming and not moving) then return nil end
    local serving, second = self.cells[here.cell], here.second
    local serving_sms = serving ~= nil and serving.service == "sms"
    local function find(since)
        return self:best(now, function(choice)
            local cell = self.cells[choice.id]
            local entry = cell and cell.networks[choice.network]
            return choice.network == here.via and choice.id ~= here.cell and choice.tier ~= FAILED
                and not (second and choice.id == second.cell)
                and not here.tried[choice.id] and choice.signal >= NO_SERVICE + RESUME_MARGIN
                and (not choice.sms or serving_sms) and entry ~= nil and now - entry.heard <= fade(cell)
                and entry.heard >= since
        end)
    end
    -- On the move, what hid our cell may have hidden others: so rather one we've heard since, if there is one.
    return moving and find(here.lost_since or 0) or find(0)
end

-- Whether a cell we asked to take us may still answer, before we ask another. On the move, we don't wait as long: its
-- answer still counts if it comes later.
function Phone:asking(here, now)
    local ask = here.asking
    if not ask then return false end
    local limit = self:moving() and math.min(math.max(MIN_RESUME, 2 * self.resume_time), RESUME_TIMEOUT) or RESUME_TIMEOUT
    if now - ask.since < limit - 0.01 then return true end
    here.asking = nil
    return false
end

--[[ Ask a cell of our network to take us (`target`), while ours is silent (or doesn't know us): it passes this to our
network's core, which knows us, and gives the cell the key we share with it, as for a handover. There's no new
handshake, and we keep our address. With `keep` (the ID of our own cell), we ask it to take us as well as that one.

It's sealed with that key, which only we and our core can work out, with a counter from the clock: a recording of it is
no use later.
]]
function Phone:resume(here, target, now, keep)
    here.tried[target] = true
    local sealer = self:sealer_for(here, target)
    local sealed = sealer:seal({ resume = here.cell, keep = keep })
    if not sealed then return end
    self.asks = (self.asks or 0) + 1
    local ask = { cell = target, sealer = sealer, since = now, order = self.asks, keep = keep }
    here.asked[target], here.asking = ask, ask
    -- Its answer comes on its carrier's beacon channel, which we listen on, as we hear our network there.
    self:to_cell(target, { op = "resume", network = self.operator.network, via = here.via, sealed = sealed })
end

-- A cell we asked to take us does (`ask` is what we asked): carry on through it, or use it as well as ours.
function Phone:accepted(here, ask, message, signal, distance)
    local now = self.stack.clock()
    if now - ask.since > RESUME_TIMEOUT then return end
    local value, sealed_at = ask.sealer:open(message.sealed)
    if type(value) ~= "table" or type(value.address) ~= "number" or value.address % 1 ~= 0
        or value.address < 1 or value.address >= 0xFFFFFFFF then
        return
    end
    here.asked[ask.cell], here.tried[ask.cell] = nil, nil
    if here.asking == ask then here.asking = nil end
    self.resume_time = now - ask.since
    -- We may have asked another since, as it took long. Our network goes by what we asked last, so if that one took us
    -- already, this one no longer counts.
    if ask.order < here.taken then return end
    here.taken = ask.order
    self.failed:remove(ask.cell)

    -- What belongs to the cell, from now on.
    local link = {
        cell = ask.cell, sealer = ask.sealer, version = self:version_of(ask.cell),
        last_heard = now, last_check = now, unanswered = 0, fast_check = false,
    }
    if ask.keep and ask.cell ~= here.cell then
        if here.second then self:left(here, here.second) end
        here.second = link
        self:heard_from_cell(link, signal, distance)
        self:links_changed(here)
        self:set_downlink(link, value.dl)
        -- If ours went meanwhile, this is our first at once.
        return self:check(here)
    end

    local from, lost_since = here.cell, here.lost_since or here.last_heard
    self:left(here, here)
    if here.second then self:left(here, here.second) end
    if here.fading and from ~= ask.cell and self.cells[from] then self.cells[from].lost = now end
    for _, field in ipairs(LINK_FIELDS) do here[field] = link[field] end
    -- (Our network has us at this cell only, now.)
    here.second, here.links_at = nil, nil
    self.cell = here.cell
    here.fading, here.confirming, here.candidate, here.reported, here.lost_since = nil, nil, nil, nil, lost_since
    if from ~= here.cell then self:event("handover", { from = from, to = here.cell }) end
    if value.address ~= self.address then self:set_address(value.address) end
    self:update_listening()
    -- Off a cell which only carries messages, we have a route for packets again at once.
    self:update_route()
    self:heard_from_cell(here, signal, distance)
    self:set_downlink(here, value.dl)
    self:service_back(here)
    self.downlink_since = common.counter_time(sealed_at)
end

--[[ We can reach our network again, after losing our cell for a while (or attaching again): ask for what was sent to
us meanwhile, which our network kept; send what we held; and have our connections resend what's in flight now, rather
than when their timers (which wait twice as long each time they run out) next do.

Our network only sends again what it sent before we asked (as our cell says, from when we sealed the asking). So we ask
first: the answers to what we held come after, and aren't sent twice.

What we sent since we last heard our cell, we send again too, as it may have been gone already. It has the number it had,
so what did get through isn't taken twice. ]]
function Phone:service_back(here)
    if self.downlink_since and here.sealer then self:tell(here, { resync = self.downlink_since }) end
    local sent, since, now = self.sent, here.lost_since, self.stack.clock()
    self.sent, here.lost_since = {}, nil
    if since and self:numbered(here) then
        -- (A moment more, as what we sent just before that may have been lost as well.)
        for _, item in ipairs(sent) do
            if item.at >= since - 0.1 and now - item.at <= HOLD_TIME then self:uplink(item.packet, item.number) end
        end
    end
    self:send_held()
    if self.address then tcp.kick(self.stack, self.address) end
    self.on_change(self)
end

-- Hold a packet we can't send yet, as we've no cell to send it through for now.
function Phone:hold(packet, number)
    local held = self.held or {}
    self.held = held
    held[#held + 1] = { packet = packet, number = number, at = self.stack.clock() }
    if #held > MAX_HELD then table.remove(held, 1) end
end

-- Send the packets we held, unless they're too old to be any use.
function Phone:send_held()
    local held, now = self.held, self.stack.clock()
    self.held = nil
    if not held then return end
    for _, item in ipairs(held) do
        if now - item.at <= HOLD_TIME then self:uplink(item.packet, item.number) end
    end
end

--- Describe the phone.
--
-- @treturn table Its state, cell, address and subscriber; the second cell it uses at once with its own, if it does, and
-- whether it may (`second`, `two_links`); the cells it may use which it hears (`cells`); every cell it
-- has heard lately, of any network, each with the carrier it's on and that carrier's band (`heard`); the networks
-- around; what has happened lately (`events`); whether it's
-- roaming; the bands it may use, and the cell it's pinned to, if it was told (`bands`, `pinned`); the network it has
-- been told to use (`selection`); the networks it may roam on (`partners`); and which of
-- those it treats as home (`equivalent`).
function Phone:info()
    local now = self.stack.clock()
    local cells = {}
    for id, cell in pairs(self.cells) do
        for name in pairs(cell.networks) do
            cells[#cells + 1] = { id = id, signal = cell.signal, area = cell.area, network = name }
        end
    end
    table.sort(cells, function(a, b)
        if a.signal ~= b.signal then return a.signal > b.signal end
        if a.id ~= b.id then return a.id < b.id end
        return a.network < b.network
    end)

    local second = self.state == "attached" and self.here.second and self.here.second.cell or nil
    -- Each cell we heard, once for each network it serves.
    local heard, names, networks = {}, {}, {}
    for id, cell in pairs(self.heard) do
        if now - cell.heard <= FORGET then
            for name, entry in pairs(cell.networks) do
                local age = now - entry.heard
                local carrier, band = bands.carrier_of(cell.ul or 0)
                heard[#heard + 1] = {
                    id = id, network = name, signal = cell.signal, area = cell.area, load = cell.load, age = age,
                    band = band, carrier = carrier, interval = cell.interval, distance = cell.distance,
                    service = cell.service, name = cell.name,
                    pos = cell.pos and { cell.pos[1], cell.pos[2], cell.pos[3] },
                    -- Heard lately enough to use.
                    fresh = age <= silence(cell),
                    verified = entry.verified, serving = id == self.cell and name == self.via and self.state == "attached",
                    second = id == second and name == self.via or nil,
                }
                if age <= silence(cell) and not names[name] then
                    names[name] = true
                    networks[#networks + 1] = name
                end
            end
        end
    end
    table.sort(heard, function(a, b)
        if a.fresh ~= b.fresh then return a.fresh end
        if a.signal ~= b.signal then return a.signal > b.signal end
        if a.id ~= b.id then return a.id < b.id end
        return a.network < b.network
    end)
    table.sort(networks)
    -- The strongest cell heard lately, of any network: the one a phone without a SIM shows the signal of.
    local strongest
    for _, cell in ipairs(heard) do
        if cell.fresh then
            strongest = cell
            break
        end
    end

    local partners, equivalent = {}, {}
    for network in pairs(self.partners) do partners[network] = true end
    for network in pairs(self.equivalent) do equivalent[network] = true end

    local events = {}
    for i, event in ipairs(self.events) do
        events[i] = {}
        for k, v in pairs(event) do events[i][k] = v end
    end

    -- The bands we may use, lowest first, if we were told which.
    local allowed
    if self.allowed_bands then
        allowed = {}
        for _, band in ipairs(bands.cellular()) do
            if self.allowed_bands[band.name] then allowed[#allowed + 1] = band.name end
        end
    end

    return {
        state = self.state, cell = self.cell, address = self.address, subscriber = self.subscriber,
        rejected = self.rejected, activation_error = self.activation_error, cells = cells, networks = networks,
        heard = heard, strongest = strongest, events = events, network = self.operator and self.operator.network,
        roaming = self:roaming(), selection = self.selection, partners = partners, equivalent = equivalent,
        bands = allowed, pinned = self.pinned, second = second, two_links = self.two_links,
        messages_only = self.state == "attached" and self:messages_only() or nil,
        -- Our cell has gone quiet for now: we show no bars until it's back, or we're through another.
        fading = self.state == "attached" and self.here.fading ~= nil or nil,
        -- How long ago we last sent and received a packet, in seconds: the status bar's arrows light up for a while.
        sent_age = self.sent_at and now - self.sent_at, received_age = self.received_at and now - self.received_at,
        -- A cell or core newer than we are was heard lately: if we can't attach, that may be why.
        newer = self.newer_heard ~= nil and now - self.newer_heard <= FORGET,
        -- The time zone our network says, in minutes ahead of UTC.
        time_zone = self:network_time_zone(),
    }
end

--[[- The cells heard lately which say where they are, and how far away each was each time we measured it over the
last few seconds: what we work out where we are from, and what GPS can add to its hosts.

@treturn { { id = number, x = number, y = number, z = number, distance = number, age = number, verified = boolean }... }
Each fix: the cell, where it says it is, how far away it was, how many seconds ago, and whether the cell's system
information checked out (as our network's does, and partners'), rather than being something anyone could fake.
]]
function Phone:fixes()
    local now, ids = self.stack.clock(), {}
    for id in pairs(self.heard) do ids[#ids + 1] = id end
    table.sort(ids)
    local fixes = {}
    for _, id in ipairs(ids) do
        local cell = self.heard[id]
        if cell.pos and cell.track and now - cell.heard <= FORGET then
            local verified = false
            for _, entry in pairs(cell.networks) do
                if entry.verified then verified = true end
            end
            for _, seen in ipairs(cell.track) do
                fixes[#fixes + 1] = {
                    id = id, x = cell.pos[1], y = cell.pos[2], z = cell.pos[3], distance = seen.distance,
                    age = now - seen.at, verified = verified,
                }
            end
        end
    end
    return fixes
end

--[[- Work out where we are, from the cells heard which say where they are, and how far away each was lately (which
also says how we're moving). Cells whose system information checked out (our network's, and partners') are used if
they're enough; otherwise any which say where they are, which anyone could fake.

@treturn[1] number Our `x` position.
@treturn[1] number Our `y` position.
@treturn[1] number Our `z` position.
@treturn[1] number How far off that may be, in blocks: 0 if it's exact (we haven't moved lately).
@treturn[2] nil If we can't tell.
@treturn[2] string Why not.
]]
function Phone:locate()
    local checked, all = {}, self:fixes()
    for _, fix in ipairs(all) do
        if fix.verified then checked[#checked + 1] = fix end
    end
    local x, y, z, off = solver.locate(checked)
    if not x and #all > #checked then x, y, z, off = solver.locate(all) end
    if x then return x, y, z, off end
    if y == "ambiguous" then return nil, "The cells around are all at one height: this could be above or below them" end
    return nil, "Too few cells around say where they are"
end

--- Stop the phone, giving up its address.
function Phone:stop()
    self.stack:cancel(self.timer)
    self.stack:off_frame(common.FRAME, self.frame_handler)
    self.routed = nil
    self.stack:remove_routes(function(route) return route.source == "cell" end)
    self.stack:remove_interface("cell")
    if self.stack.interfaces[INTERFACE] then self.stack:remove_interface(INTERFACE) end
end

return {
    new = new,
    INTERFACE = INTERFACE,
    check_message = check_message,
}
