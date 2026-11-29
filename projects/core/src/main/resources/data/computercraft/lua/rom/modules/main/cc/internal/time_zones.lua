-- SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[- Time zones, as the real world has them: how far ahead of (or behind) UTC each is, and a place which keeps it.

A computer's time zone shifts its in-game clock (see [`os.setTimeZone`]): with a world which is the Earth, whose day
comes earlier the further east one is, the clock can say the time it is where the computer is. A cellular network may
say the time zone of its cells, which phones set themselves to.

Minecraft's day has no seasons, so these are standard times, without summer time.

> [!DANGER]
> This is an internal module and SHOULD NOT be used in your own code.

@local
]]

--- The earliest time zone, in minutes east of UTC: UTC-12:00.
local MIN = -12 * 60

--- The latest time zone, in minutes east of UTC: UTC+14:00.
local MAX = 14 * 60

--[[ Every time zone in use, in minutes east of UTC, with a place which keeps it (short enough that the zone and the
place fit a pocket computer's screen, with a mark before them). ]]
local ZONES = {
    { -720, "Baker Island" },
    { -660, "Pago Pago" },
    { -600, "Honolulu" },
    { -570, "Marquesas" },
    { -540, "Anchorage" },
    { -480, "Los Angeles" },
    { -420, "Denver" },
    { -360, "Mexico City" },
    { -300, "New York" },
    { -240, "Caracas" },
    { -210, "St. John's" },
    { -180, "Buenos Aires" },
    { -120, "South Georgia" },
    { -60, "Azores" },
    { 0, "London" },
    { 60, "Berlin" },
    { 120, "Cairo" },
    { 180, "Moscow" },
    { 210, "Tehran" },
    { 240, "Dubai" },
    { 270, "Kabul" },
    { 300, "Karachi" },
    { 330, "New Delhi" },
    { 345, "Kathmandu" },
    { 360, "Dhaka" },
    { 390, "Yangon" },
    { 420, "Bangkok" },
    { 480, "Beijing" },
    { 525, "Eucla" },
    { 540, "Tokyo" },
    { 570, "Adelaide" },
    { 600, "Sydney" },
    { 630, "Lord Howe" },
    { 660, "Noumea" },
    { 720, "Auckland" },
    { 765, "Chatham" },
    { 780, "Tonga" },
    { 840, "Kiritimati" },
}

local places = {}
for _, zone in ipairs(ZONES) do places[zone[1]] = zone[2] end

--- What a network's time zone may be, as it's said to whoever gave one which can't be.
local RULE = "A time zone is whole quarter hours from UTC-12:00 to UTC+14:00, such as UTC+01:00 or +5:30"

--[[- Whether a value is a time zone a network may say: a whole number of minutes east of UTC, in quarter hours (as every
real one is), from UTC-12:00 to UTC+14:00.

@param minutes The value, which may be anything.
@treturn boolean Whether it is one.
]]
local function is_zone(minutes)
    return type(minutes) == "number" and minutes % 15 == 0 and minutes >= MIN and minutes <= MAX
end

--- A time zone in hours, as [`os.setTimeZone`] takes it, in minutes: to the nearest minute.
--
-- @tparam number hours The time zone, in hours east of UTC.
-- @treturn number The time zone, in minutes east of UTC.
local function minutes_of(hours)
    return math.floor(hours * 60 + 0.5)
end

--[[- Write a time zone, for people to read: `UTC+05:30`, say. A time zone which isn't a whole number of minutes is
written to the nearest minute.

@tparam number hours The time zone, in hours east of UTC.
@treturn string The time zone.
]]
local function format(hours)
    local minutes = minutes_of(hours)
    local sign = minutes < 0 and "-" or "+"
    minutes = math.abs(minutes)
    return ("UTC%s%02d:%02d"):format(sign, math.floor(minutes / 60), minutes % 60)
end

--[[- Read a time zone someone typed: `UTC+1`, `+5:30`, `-3.5`, `GMT-2`, `UTC` or `0`, say.

@tparam string text What they typed.
@treturn number|nil The time zone, in hours east of UTC, or `nil` if it isn't one. Whether it's one a network or a
computer may have is for the caller to check.
]]
local function parse(text)
    if type(text) ~= "string" then return nil end
    local rest = text:gsub("%s", ""):upper()
    rest = rest:gsub("^UTC", ""):gsub("^GMT", "")
    if rest == "" or rest == "Z" then return 0 end
    local sign, number = rest:match("^([+-]?)(.+)$")
    local hours
    local h, m = number:match("^(%d%d?):(%d%d)$")
    if h then
        if tonumber(m) >= 60 then return nil end
        hours = tonumber(h) + tonumber(m) / 60
    elseif number:find("^%d+%.?%d*$") or number:find("^%.%d+$") then
        hours = tonumber(number)
    end
    if not hours then return nil end
    return sign == "-" and -hours or hours
end

--- The place which keeps a time zone, if it's one in use.
--
-- @tparam number hours The time zone, in hours east of UTC.
-- @treturn string|nil The place, such as `"Berlin"`, or `nil` if no place keeps it.
local function place_of(hours)
    local minutes = minutes_of(hours)
    if minutes / 60 ~= hours then return nil end
    return places[minutes]
end

--[[- Every time zone in use, earliest first.

@treturn { { hours = number, minutes = number, name = string, place = string }... } Each time zone, in hours and minutes
east of UTC, written as [`format`] writes it, and a place which keeps it.
]]
local function list()
    local result = {}
    for i, zone in ipairs(ZONES) do
        result[i] = { hours = zone[1] / 60, minutes = zone[1], name = format(zone[1] / 60), place = zone[2] }
    end
    return result
end

return {
    MIN = MIN, MAX = MAX, RULE = RULE,
    is_zone = is_zone, minutes_of = minutes_of, format = format, parse = parse, place_of = place_of, list = list,
}
