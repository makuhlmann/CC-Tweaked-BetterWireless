-- SPDX-FileCopyrightText: 2019 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

describe("The os library", function()
    describe("os.date and os.time", function()
        it("round trips correctly", function()
            local t = math.floor(os.epoch("local") / 1000)
            local T = os.date("*t", t)

            expect(os.time(T)):eq(t)
        end)

        it("dst field is guessed", function()
            local T = os.date("*t")
            local t = os.time(T)
            expect(T.isdst):type("boolean")
            T.isdst = nil
            expect(os.time(T)):eq(t) -- if isdst is absent uses correct default
        end)

        it("has 365 days in a year", function()
            local T = os.date("*t")
            local t = os.time(T)
            T.year = T.year - 1
            local t1 = os.time(T)
            local delta = (t - t1) / (24 * 3600) - 365
            -- allow for leap years
            assert(math.abs(delta) < 2, ("expected abs(%d )< 2"):format(delta))
        end)

        it("os.date uses local timezone", function()
            local epoch = os.epoch("local") / 1000
            local date = os.time(os.date("*t"))
            assert(date - epoch <= 2, ("expected %d - %d <= 2, but not the case"):format(date, epoch))
        end)
    end)

    describe("os.date", function()
        it("formats as expected", function()
            -- From the PUC Lua tests, hence the weird style
            local t = os.epoch("local")
            local T = os.date("*t", t)

            _G.T = T
            loadstring(os.date([[assert(T.year==%Y and T.month==%m and T.day==%d and
              T.hour==%H and T.min==%M and T.sec==%S and
              T.wday==%w+1 and T.yday==%j and type(T.isdst) == 'boolean')]], t))()

            T = os.date("!*t", t)
            _G.T = T
            loadstring(os.date([[!assert(T.year==%Y and T.month==%m and T.day==%d and
              T.hour==%H and T.min==%M and T.sec==%S and
              T.wday==%w+1 and T.yday==%j and type(T.isdst) == 'boolean')]], t))()
        end)

        describe("produces output consistent with PUC Lua", function()
            -- Create a separate test for each code, just so it's easier to see what's broken
            local t1 = os.time { year = 2000, month = 10, day = 1, hour = 23, min = 12, sec = 17 }
            local function exp_code(code, value)
                it(("for code '%s'"):format(code), function()
                    expect(os.date(code, t1)):eq(value)
                end)
            end

            -- TODO: Java 16 apparently no longer treats TextStyle.FULL as full and will render Sun instead of Sunday.
            exp_code("%a", "Sun")
            exp_code("%A", "Sunday")
            exp_code("%b", "Oct")
            exp_code("%B", "October")
            exp_code("%c", "Sun Oct  1 23:12:17 2000")
            exp_code("%C", "20")
            exp_code("%d", "01")
            exp_code("%D", "10/01/00")
            exp_code("%e", " 1")
            exp_code("%F", "2000-10-01")
            exp_code("%g", "00")
            exp_code("%G", "2000")
            exp_code("%h", "Oct")
            exp_code("%H", "23")
            exp_code("%I", "11")
            exp_code("%j", "275")
            exp_code("%m", "10")
            exp_code("%M", "12")
            exp_code("%n", "\n")
            exp_code("%p", "PM")
            exp_code("%r", "11:12:17 PM")
            exp_code("%R", "23:12")
            exp_code("%S", "17")
            exp_code("%t", "\t")
            exp_code("%T", "23:12:17")
            exp_code("%u", "7")
            exp_code("%U", "40")
            exp_code("%V", "39")
            exp_code("%w", "0")
            exp_code("%W", "39")
            exp_code("%x", "10/01/00")
            exp_code("%X", "23:12:17")
            exp_code("%y", "00")
            exp_code("%Y", "2000")
            exp_code("%%", "%")

            it("%r at 12 AM", function() expect(os.date("!%r", 1670373922)):eq("12:45:22 AM") end)
            it("%I at 12 AM", function() expect(os.date("!%I", 1670373922)):eq("12") end)

            it("zones are numbers", function()
                local zone = os.date("%z", t1)
                if not zone:match("^[+-]%d%d%d%d$") then
                    error("Invalid zone: " .. zone)
                end
            end)

            it("zones id is made of letters", function()
                local zone = os.date("%Z", t1)
                if not zone:match("^%a%a+$") then
                    error("Non letter character in zone: " .. zone)
                end
            end)

            local t2 = os.time { year = 2000, month = 10, day = 1, hour = 3, min = 12, sec = 17 }
            it("for code '%I' #2", function()
                expect(os.date("%I", t2)):eq("03")
            end)
        end)
    end)

    describe("os.setKeepLoaded", function()
        it("fails on computers which cannot be kept loaded", function()
            expect.error(os.setKeepLoaded, true):eq("This computer cannot be kept loaded")
            expect(os.getKeepLoaded()):eq(false)
        end)

        it("can always be turned off", function()
            os.setKeepLoaded(false)
            expect(os.getKeepLoaded()):eq(false)
        end)
    end)

    describe("os.time", function()
        it("supports in-game time", function()
            expect(os.time("ingame")):equal(os.time())
        end)

        it("supports local and utc time", function()
            os.time("utc")
            os.time("local")
        end)

        it("fails on other times", function()
            expect.error(os.time, "unknown"):eq("Unsupported operation")
        end)

        it("maps directly to seconds", function()
            local t1 = os.time { year = 2000, month = 10, day = 1, hour = 23, min = 12, sec = 17 }
            local t2 = os.time { year = 2000, month = 10, day = 1, hour = 23, min = 10, sec = 19 }
            expect(t1 - t2):eq(60 * 2 - 2)
        end)

        it("uses correct date table default for hour", function()
            local t1 = os.time { year = 1970, month = 1, day = 1, hour = nil, min = 0, sec = 0 }
            local t2 = os.time { year = 1970, month = 1, day = 1, hour = 12, min = 0, sec = 0 }
            expect(t1):eq(t2)
        end)

        it("uses correct date table default for min", function()
            local t1 = os.time { year = 1970, month = 1, day = 1, hour = 0, min = nil, sec = 0 }
            local t2 = os.time { year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = 0 }
            expect(t1):eq(t2)
        end)

        it("uses correct date table default for sec", function()
            local t1 = os.time { year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = nil }
            local t2 = os.time { year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = 0 }
            expect(t1):eq(t2)
        end)
    end)

    describe("os.day", function()
        it("supports in-game time", function()
            expect(os.day("ingame")):equal(os.day())
        end)

        it("supports local and utc time", function()
            os.day("utc")
            os.day("local")
        end)

        it("fails on other times", function()
            expect.error(os.day, "unknown"):eq("Unsupported operation")
        end)
    end)

    describe("os.epoch", function()
        it("supports in-game time", function()
            local in_game = os.epoch("ingame")
            local default = os.epoch()
            assert(math.abs(default - in_game) < 5)
        end)

        it("supports local and utc time", function()
            os.epoch("utc")
            os.epoch("local")
        end)

        it("fails on other times", function()
            expect.error(os.epoch, "unknown"):eq("Unsupported operation")
        end)
    end)

    describe("os.setTimeZone", function()
        -- Run a test, and leave the time zone and .settings as they were.
        local function zoned(fn)
            local before
            if fs.exists(".settings") then
                local file = fs.open(".settings", "r")
                before = file.readAll()
                file.close()
            end
            local ok, err = pcall(fn)
            os.setTimeZone(nil)
            settings.unset("test.unsaved")
            if before then
                local file = fs.open(".settings", "w")
                file.write(before)
                file.close()
            else
                fs.delete(".settings")
            end
            if not ok then error(err, 0) end
        end

        local function saved()
            local file = fs.open(".settings", "r")
            local value = textutils.unserialise(file.readAll())
            file.close()
            return value
        end

        it("is the world's own clock to begin with", function()
            zoned(function()
                expect(os.getTimeZone()):eq(0)
                expect(settings.getDetails("os.time_zone")):matches { default = 0, type = "number" }
            end)
        end)

        it("shifts the in-game time, day and epoch together", function()
            zoned(function()
                local time, day, epoch = os.time(), os.day(), os.epoch()
                os.setTimeZone(5.5)
                expect(os.getTimeZone()):eq(5.5)
                expect(os.time()):eq((time + 5.5) % 24)
                expect(os.day()):eq(day + math.floor((time + 5.5) / 24))
                expect(os.epoch()):eq(epoch + 5.5 * 3600000)
                for _, locale in ipairs { "ingame", "INGAME" } do
                    expect(os.time(locale)):eq(os.time())
                    expect(os.day(locale)):eq(os.day())
                    expect(os.epoch(locale)):eq(os.epoch())
                end

                -- Behind the world's clock: the day before, at midnight.
                os.setTimeZone(-3.5)
                expect(os.time()):eq((time - 3.5) % 24)
                expect(os.day()):eq(day + math.floor((time - 3.5) / 24))
                expect(os.epoch()):eq(epoch - 3.5 * 3600000)
                expect(os.day() * 86400000 + os.time() * 3600000):eq(os.epoch())

                -- And back.
                os.setTimeZone(nil)
                expect({ os.time(), os.day(), os.epoch() }):same { time, day, epoch }
            end)
        end)

        it("leaves real time and dates as they are", function()
            zoned(function()
                local date = { year = 2000, month = 10, day = 1, hour = 23, min = 12, sec = 17 }
                local stamp, utc = os.time(date), os.day("utc")
                os.setTimeZone(9)
                expect(os.time(date)):eq(stamp)
                expect(os.day("utc")):eq(utc)
                expect(math.abs(os.epoch("utc") - os.epoch("local")) < 86400000):eq(true)
                -- And says what's wrong as it did.
                expect.error(os.time, "unknown"):eq("Unsupported operation")
                expect.error(os.day, "unknown"):eq("Unsupported operation")
                expect.error(os.epoch, "unknown"):eq("Unsupported operation")
            end)
        end)

        it("is kept, without keeping settings a program didn't save", function()
            zoned(function()
                settings.set("test.unsaved", true)
                os.setTimeZone(2)
                expect(saved()["os.time_zone"]):eq(2)
                expect(saved()["test.unsaved"]):eq(nil)
                -- As the computer reads its settings when it starts.
                settings.unset("os.time_zone")
                expect(os.getTimeZone()):eq(0)
                settings.load(".settings")
                expect(os.getTimeZone()):eq(2)

                -- None is kept as none.
                for i = 1, 2 do
                    os.setTimeZone(2)
                    os.setTimeZone(i == 1 and 0 or nil)
                    expect(os.getTimeZone()):eq(0)
                    expect(saved()["os.time_zone"]):eq(nil)
                end
            end)
        end)

        it("is the setting, which may be set by hand", function()
            zoned(function()
                local time = os.time()
                settings.set("os.time_zone", -2)
                expect(os.getTimeZone()):eq(-2)
                expect(os.time()):eq((time - 2) % 24)
                -- What isn't a time zone counts as none.
                for _, bad in ipairs { 40, -13, 0 / 0 } do
                    settings.set("os.time_zone", bad)
                    expect(os.getTimeZone()):eq(0)
                    expect(os.time()):eq(time)
                end
            end)
        end)

        it("validates its argument", function()
            zoned(function()
                expect.error(os.setTimeZone, "1"):eq("bad argument #1 (number expected, got string)")
                for _, bad in ipairs { 14.5, -12.25, 0 / 0, math.huge } do
                    expect.error(os.setTimeZone, bad):eq("A time zone is from -12 to 14 hours")
                end
                os.setTimeZone(14)
                os.setTimeZone(-12)
                expect(os.getTimeZone()):eq(-12)
            end)
        end)

        it("sets alarms by the time in the time zone", function()
            zoned(function()
                os.setTimeZone(5.5)
                local alarm = os.setAlarm(6)
                expect(type(alarm)):eq("number")
                os.cancelAlarm(alarm)
                expect.error(os.setAlarm, 24):eq("Number out of range")
                expect.error(os.setAlarm, -0.5):eq("Number out of range")
                expect.error(os.setAlarm, "6"):eq("bad argument #1 (number expected, got string)")
            end)
        end)
    end)

    describe("os.loadAPI", function()
        it("validates arguments", function()
            expect.error(os.loadAPI, nil):eq("bad argument #1 (string expected, got nil)")
        end)
    end)

    describe("os.unloadAPI", function()
        it("validates arguments", function()
            expect.error(os.loadAPI, nil):eq("bad argument #1 (string expected, got nil)")
        end)
    end)

    describe("os.queueEvent", function()
        local function roundtrip(...)
            local event_name = ("event_%08x"):format(math.random(1, 0x7FFFFFFF))
            os.queueEvent(event_name, ...)
            return select(2, os.pullEvent(event_name))
        end

        it("preserves references in tables", function()
            local tbl = {}
            local xs = roundtrip({ tbl, tbl })
            expect(xs[1]):eq(xs[2])
        end)

        it("handles recursive tables", function()
            local tbl = {}
            tbl[1] = tbl

            local xs = roundtrip(tbl)
            expect(xs):eq(xs[1])
        end)

        it("does not preserve references in separate args", function()
            -- I'm not sure I like this behaviour, but it is what CC has always done.
            local tbl = {}
            local xs, ys = roundtrip(tbl, tbl)
            expect(xs):ne(ys)
        end)

        it("clones objects", function()
            local tbl = {}
            local xs = roundtrip(tbl)
            expect(xs):ne(tbl)
        end)
    end)
end)
