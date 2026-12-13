-- SPDX-FileCopyrightText: 2019 The CC: Tweaked Developers
--
-- SPDX-License-Identifier: MPL-2.0

local capture = require "test_helpers".capture_program

describe("The gps program", function()
    it("displays its usage when given no arguments", function()
        expect(capture("gps"))
            :matches { ok = true, output = "Usages:\ngps host [power <dBm>]\ngps host <x> <y> <z> [power <dBm>]\ngps locate [cells]\n", error = "" }
    end)

    it("fails on a pocket computer", function()
        stub(_G, "pocket", {})

        expect(capture("gps host"))
            :matches { ok = true, output = "GPS Hosts must be stationary\n", error = "" }
    end)

    it("can locate the computer", function()
        local locate = stub(gps, "locate", function() print("Some debugging information.") end)

        expect(capture("gps locate"))
            :matches { ok = true, output = "Some debugging information.\n", error = "" }
        expect(locate):called_with(5, true)
    end)

    it("can locate the computer with the cells around too", function()
        local locate = stub(gps, "locate", function() print("Some debugging information.") end)

        expect(capture("gps locate cells"))
            :matches { ok = true, output = "Some debugging information.\n", error = "" }
        expect(locate):called_with(5, true, true)
    end)
end)
