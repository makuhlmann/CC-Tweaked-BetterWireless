---
module: [kind=guide] gps_setup
---

<!--
SPDX-FileCopyrightText: 2022 The CC: Tweaked Developers

SPDX-License-Identifier: MPL-2.0
-->

# Setting up GPS
The [`gps`] API allows a computer to find its current position using a [wireless modem][`modem`]. This works by
listening to other computers (called *GPS hosts*) that already know their position and send it every two seconds,
finding the distance to those computers (with [`modem_message`]), and using that to derive its position from theirs
(with a process known as [trilateration](https://en.wikipedia.org/wiki/Trilateration)). Computers only listen, so how
far GPS works depends on the hosts: on where they are, and on how much power they send with.

In order for this to work, we need our GPS hosts set up in a specific pattern, each one differing in position on at
least one axis. This guide takes you through the process of setting up a *constellation* of GPS hosts, and using them to
determine a computer's position.

## Prerequisites
You will need:

 - Four computers.
 - Four Wireless Modems. Place them high up and in the open: like any radio, they reach much further from there. Ender
   Modems may be used too, but they are weaker radios, so the constellation will not reach as far.

Additionally, you will need another computer and a wireless modem, in order to test that GPS works!

## Picking an area
First, choose a place to build your GPS constellation. This should be a 10x10x10 cube, though you can make this smaller
if needed. A computer which stays put is found exactly, even far from a small constellation: it knows it stays put
once it hears a host again as far away as before, two to four seconds after it started listening. One which moves while
it listens (a player walking with a pocket computer) hears each host from somewhere else, so it listens until it has
heard each host twice (about four seconds) and works out how it's moving as well as where it is: exactly, if it went
steadily in a straight line. It may have turned since the last few hosts it heard, which they can't show yet, and
[`gps.locate`] allows for that in how far off it says it may be (a few blocks at walking pace). Turns earlier on make
the fit worse, and more so far from a small constellation: hosts far apart from each other, and at different heights
(on hills, or towers, hundreds of blocks apart), serve moving computers better than a cube does.

Seen from hundreds of blocks away, the hosts of a small constellation (or of one satellite) are all in much the same
direction, so a block's difference in a distance means many blocks across. A computer on the move never knows to
better than a tick when it heard each host, which alone is a fifth of a block at walking pace: from one satellite it
may be off by tens of blocks while it walks, and by hundreds once it weaves or turns, and [`gps.locate`] says so. Hosts
all at one height, as on a flat platform, can't say whether a computer is above or below them, so there's no position
at all: give at least one host another height.

Cells of a cellular network which say where they are (`celld set pos`) help with all of that. On a phone, or a computer
which listens for cells (`cell on`), `gps.locate(5, false, true)` (or `gps locate cells`) adds the cells it hears to the
hosts: one cell on the ground tells which side of a flat satellite the computer is on, and three find a walking player
to within a block or so, where the satellite alone is tens of blocks out.

Every computer must be loaded in order for other computers to use GPS, so it is recommended to build your GPS
constellation in a single chunk that will always be loaded. You may want to choose an area in an already chunk-loaded
part of your base, or in the [spawn chunks][spawn chunks]. You can use <kbd>F3+G</kbd> to view the chunk boundaries if
needed.

[spawn chunks]: https://minecraft.wiki/w/Spawn_chunk "Spawn Chunk — Minecraft Wiki"

This is the example area we will be building our constellation in:

<img alt="An empty 10x10x10 area, with the axis marked with smooth stone." src="../images/gps-constellation-area.png" class="big-image" />

## Building the constellation

 1. Place down your first computer in a corner of your area, and put a modem on top.
 2. Head to the two adjacent corners of your area, place down another two computers and put a modem on top of each.
 3. Pillar up above the first computer to the top of your cube, and place the final computer. Place a modem on the
    computer.

You should now have something like this:

<img alt="The same area as before, but with a computer in each corner." src="../images/gps-constellation-built.png" class="big-image" />

## Configuring the constellation
Now that the structure of your constellation is built, we need to configure each host in it.

 1. Press <kbd>F3</kbd> to open Minecraft's debug screen.
 2. Go back to the first computer and look at it. On the right of the screen about halfway down you should see an entry
    labelled `Targeted Block`, the numbers correspond to the position of the block that you are looking at. Write these
    numbers down.
 3. Open the computer's UI, and run `edit startup.lua`.
 4. Type the following code into the file, replacing `x`, `y`, and `z` with the coordinates you just wrote down.

    ```lua
    shell.run("gps", "host", x, y, z)
    ```

    To reach further, give the host more power (in dBm: 30 reaches several times as far as the default, and placed
    computers may go up to 50):

    ```lua
    shell.run("gps", "host", x, y, z, "power", 30)
    ```
 5. Save the file, and then reboot the computer (hold <kbd>Ctrl+R</kbd> or run the `reboot` program) to run the startup
    program.

Repeat this process for the other three computers.

Congratulations, your constellation is now fully set up! You can test it by placing another computer close by, placing a
wireless modem on it, and running the `gps locate` program (or calling the [`gps.locate`] function).
