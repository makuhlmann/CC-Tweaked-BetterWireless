-- SPDX-FileCopyrightText: 2020 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

--[[- Loads the given API into the global environment.

This function loads and executes the file at the given path, and all global
variables and functions exported by it will by available through the use of
`myAPI.<function name>`, where `myAPI` is the base name of the API file.

@tparam string path The path of the API to load.
@treturn boolean Whether or not the API was successfully loaded.
@since 1.2

@deprecated When possible it's best to avoid using this function. It pollutes
the global table and can mask errors.

[`require`] should be used to load libraries instead.
]]
function loadAPI(path) end

--- Unloads an API which was loaded by [`os.loadAPI`].
--
-- This effectively removes the specified table from `_G`.
--
-- @tparam string name The name of the API to unload.
-- @since 1.2
-- @deprecated See [`os.loadAPI`] for why.
function unloadAPI(name) end

--[[- Pause execution of the current thread and waits for any events matching
`filter`.

This function [yields][`coroutine.yield`] the current process and waits for it
to be resumed with a vararg list where the first element matches `filter`.
If no `filter` is supplied, this will match all events.

Unlike [`os.pullEventRaw`], it will stop the application upon a "terminate"
event, printing the error "Terminated".

@tparam[opt] string filter Event to filter for.
@treturn string event The name of the event that fired.
@treturn any param... Optional additional parameters of the event.
@usage Listen for `mouse_click` events.

    while true do
        local event, button, x, y = os.pullEvent("mouse_click")
        print("Button", button, "was clicked at", x, ",", y)
    end

@usage Listen for multiple events.

    while true do
        local eventData = {os.pullEvent()}
        local event = eventData[1]

        if event == "mouse_click" then
            print("Button", eventData[2], "was clicked at", eventData[3], ",", eventData[4])
        elseif event == "key" then
            print("Key code", eventData[2], "was pressed")
        end
    end

@see os.pullEventRaw To pull the terminate event.
@changed 1.3 Added filter argument.
]]
function pullEvent(filter) end

--[[- Pause execution of the current thread and waits for events, including the
`terminate` event.

This behaves almost the same as [`os.pullEvent`], except it allows you to handle
the `terminate` event yourself - the program will not stop execution when
<kbd>Ctrl+T</kbd> is pressed.

@tparam[opt] string filter Event to filter for.
@treturn string event The name of the event that fired.
@treturn any param... Optional additional parameters of the event.
@usage Listen for `terminate` events.

    while true do
        local event = os.pullEventRaw()
        if event == "terminate" then
            print("Caught terminate event!")
        end
    end

@see os.pullEvent To pull events normally.
]]
function pullEventRaw(filter) end

--- Pauses execution for the specified number of seconds, alias of [`_G.sleep`].
--
-- @tparam[opt=0] number time The number of seconds to sleep for, rounded up to
-- the nearest multiple of 0.05.
function sleep(time) end

--- Get the current CraftOS version (for example, `CraftOS 1.9`).
--
-- This is defined by `bios.lua`. For the current version of CC:Tweaked, this
-- should return `CraftOS 1.9`.
--
-- If you need to check for the presence of a feature, it is usually better to
-- rely on feature detection, rather than comparing CraftOS versions.
--
-- @treturn string The current CraftOS version.
-- @usage os.version()
-- @see _G._HOST
function version() end

--[[- Run the program at the given path with the specified environment and
arguments.

This function does not resolve program names like the shell does. This means
that, for example, `os.run("edit")` will not work. As well as this, it does not
provide access to the [`shell`] API in the environment. For this behaviour, use
[`shell.run`] instead.

If the program cannot be found, or failed to run, it will print the error and
return `false`. If you want to handle this more gracefully, use an alternative
such as [`loadfile`].

@tparam table env The environment to run the program with.
@tparam string path The exact path of the program to run.
@param ... The arguments to pass to the program.
@treturn boolean Whether or not the program ran successfully.
@usage Run the default shell from within your program:

    os.run({}, "/rom/programs/shell.lua")

@see shell.run
@see loadfile
]]
function run(env, path, ...) end

--[[- Set this computer's time zone: how many hours its in-game clock is ahead of the world's own.

[`os.time`], [`os.day`] and [`os.epoch`] (for the in-game clock: `"ingame"`, or nothing) give the time in this time
zone, and [`os.setAlarm`] takes it. With a world which is the Earth, where the sun rises earlier the further east one
is, a computer can so keep the time where it is: as places do, with the real world's time zones (`1` for UTC+01:00,
`5.5` for UTC+05:30, `-3.5` for UTC-03:30), or to the minute, by its longitude (east of the world's own clock, which is
at 0°: an hour for every 15°).

The time zone is kept (in the `os.time_zone` setting, in `.settings`), and is still set after the computer restarts.
A phone sets it from its network's cells, unless it's told not to (`cell timezone`).

Real time ([`os.time`] with `"utc"` or `"local"`, and [`os.date`]) isn't shifted. Alarms already set go off when they
were set to, by the old time zone.

@tparam number|nil zone The time zone, in hours, from -12 to 14; or `nil` (or `0`) for the world's own clock.
@throws If the time zone is outside that.
@usage Keep the time in Berlin, an hour ahead of the world's own clock.

    os.setTimeZone(1)
    print(textutils.formatTime(os.time()))
@see os.getTimeZone
]]
function setTimeZone(zone) end

--- Get this computer's time zone, as [`os.setTimeZone`] set it.
--
-- @treturn number How many hours this computer's in-game clock is ahead of the world's own: `0` for none.
-- @see os.setTimeZone
function getTimeZone() end
