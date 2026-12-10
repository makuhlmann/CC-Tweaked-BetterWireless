// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.jspecify.annotations.Nullable;
import org.junit.jupiter.api.Test;

import java.util.function.IntBinaryOperator;

import static org.junit.jupiter.api.Assertions.*;

class CorridorSearchTest {
    private static final int FLOOR = 50;
    private static final int GROUND = 100;
    private static final RadioEnvironment ENV = RadioEnvironment.DEFAULT;
    private static final BlockRadioInfo ROCK = BlockRadioInfo.full(RadioMaterial.ROCK);

    @FunctionalInterface
    private interface Open {
        boolean test(int x, int y, int z);
    }

    /** Rock below the ground, with tunnels where {@code open} says, and air above the ground. */
    private static class World implements CorridorSearch.World {
        final IntBinaryOperator ground;
        final Open open;
        int unknowns;

        World(IntBinaryOperator ground, Open open) {
            this.ground = ground;
            this.open = open;
        }

        World(Open open) {
            this((x, z) -> GROUND, open);
        }

        @Override
        public @Nullable BlockRadioInfo block(int x, int y, int z) {
            if (y >= ground.applyAsInt(x, z) || open.test(x, y, z)) return BlockRadioInfo.AIR;
            return ROCK;
        }

        @Override
        public int groundHeight(int x, int z) {
            return ground.applyAsInt(x, z);
        }

        @Override
        public void unknown(int x, int y, int z, double dx, double dy, double dz) {
            unknowns++;
        }
    }

    // A tunnel 3 wide and 3 tall, from FLOOR up, along the segments between some points (x, z), each 3 wide about it.
    private static Open tunnel(double... points) {
        return (x, y, z) -> {
            if (y < FLOOR || y >= FLOOR + 3) return false;
            var px = x + 0.5;
            var pz = z + 0.5;
            for (var i = 0; i + 3 < points.length; i += 2) {
                if (near(px, pz, points[i], points[i + 1], points[i + 2], points[i + 3]) <= 1.5) return true;
            }
            return false;
        };
    }

    // How far a point is from a segment.
    private static double near(double px, double pz, double ax, double az, double bx, double bz) {
        var dx = bx - ax;
        var dz = bz - az;
        var t = Math.clamp(((px - ax) * dx + (pz - az) * dz) / (dx * dx + dz * dz), 0, 1);
        return Math.hypot(px - (ax + t * dx), pz - (az + t * dz));
    }

    private static double[] at(double x, double z) {
        return new double[]{ x, FLOOR + 1.5, z };
    }

    private static Corridor find(World world, double[] from, double[] to, CorridorSearch.Outcome expected) {
        var result = CorridorSearch.find(world, from, to, ENV);
        assertEquals(expected, result.outcome());
        var corridor = result.corridor();
        assertNotNull(corridor);
        return corridor;
    }

    private static String describe(Corridor corridor) {
        var out = new StringBuilder();
        for (var point : corridor.path()) out.append(String.format("(%.1f, %.1f, %.1f) ", point[0], point[1], point[2]));
        return out.toString();
    }

    private static double totalTurn(Corridor corridor) {
        var total = 0.0;
        for (var i = 0; i < corridor.turnCount(); i++) total += corridor.turn(i);
        return Math.toDegrees(total);
    }

    // What the way loses beyond free space over its length and the tunnel's walls: its turns.
    private static double turns(Corridor corridor, double frequency) {
        var loss = 0.0;
        for (var i = 0; i < corridor.turnCount(); i++) {
            loss += Corridor.turnLoss(RadioMaterial.ROCK, corridor.turn(i), 30, 30, frequency);
        }
        return loss;
    }

    @Test
    void aStraightTunnelNeedsNoWay() {
        var world = new World(tunnel(0, 0, 300, 0));
        assertEquals(CorridorSearch.Outcome.NONE, CorridorSearch.find(world, at(0.5, 0.5), at(280.5, 0.5), ENV).outcome());
    }

    @Test
    void roundACorner() {
        var world = new World(tunnel(0, 0.5, 100, 0.5, 100, 100));
        var corridor = find(world, at(0.5, 0.5), at(100.5, 99.5), CorridorSearch.Outcome.TARGET);
        assertEquals(90, totalTurn(corridor), 15, "Turns through a right angle: " + describe(corridor));
        assertTrue(corridor.metres() > 180 && corridor.metres() < 205, "Along both legs: " + corridor.metres());

        // A right-angled corner costs a lot, more at higher frequencies.
        var low = turns(corridor, 450);
        var high = turns(corridor, 2400);
        assertTrue(low > 25 && low < 60, "450MHz: " + low);
        assertTrue(high > low, "2.4GHz: " + high);
    }

    @Test
    void aSkylightIsntAMouth() {
        // A shaft a block across from the tunnel's ceiling up to the surface, in its first leg: open to the sky, but the
        // tunnel goes on past it.
        var tunnel = tunnel(0, 0.5, 100, 0.5, 100, 100);
        var world = new World((x, z) -> x == 50 && z == 0 ? FLOOR : GROUND, (x, y, z) -> tunnel.test(x, y, z) || (x == 50 && z == 0 && y >= FLOOR));
        var corridor = find(world, at(0.5, 0.5), at(100.5, 99.5), CorridorSearch.Outcome.TARGET);
        assertEquals(90, totalTurn(corridor), 15, describe(corridor));

        // Nor in a straight tunnel, whose straight way stays clear.
        var straight = tunnel(0, 0.5, 300, 0.5);
        var lit = new World((x, z) -> x == 50 && z == 0 ? FLOOR : GROUND, (x, y, z) -> straight.test(x, y, z) || (x == 50 && z == 0 && y >= FLOOR));
        assertEquals(CorridorSearch.Outcome.NONE, CorridorSearch.find(lit, at(0.5, 0.5), at(280.5, 0.5), ENV).outcome());
    }

    @Test
    void roundAGentleCurve() {
        // A quarter circle of radius 200, from 2° to 88°.
        var radius = 200;
        Open curve = (x, y, z) -> {
            if (y < FLOOR || y >= FLOOR + 3) return false;
            var px = x + 0.5;
            var pz = z + 0.5;
            return px >= 0 && pz >= 0 && Math.abs(Math.hypot(px, pz) - radius) <= 1.5;
        };
        var world = new World(curve);
        var from = at(radius * Math.cos(Math.toRadians(2)), radius * Math.sin(Math.toRadians(2)));
        var to = at(radius * Math.cos(Math.toRadians(88)), radius * Math.sin(Math.toRadians(88)));
        var corridor = find(world, from, to, CorridorSearch.Outcome.TARGET);

        assertEquals(86, totalTurn(corridor), 12, "Turns through the curve: " + describe(corridor));
        for (var i = 0; i < corridor.turnCount(); i++) {
            assertTrue(Math.toDegrees(corridor.turn(i)) <= 30, "Gently: " + Math.toDegrees(corridor.turn(i)));
        }
        assertTrue(turns(corridor, 900) < 12, "A gentle curve keeps its signal: " + turns(corridor, 900));
    }

    @Test
    void straightRunsAtAnAngleDontZigzag() {
        // Along X, then turning onto a long straight stretch at 37°, or 7°, to the axes.
        for (var angle : new double[]{ 37, 7 }) {
            var turn = Math.toRadians(angle);
            var endX = 60 + 300 * Math.cos(turn);
            var endZ = 300 * Math.sin(turn);
            var world = new World(tunnel(0, 0.5, 60, 0.5, endX, endZ + 0.5));
            var corridor = find(world, at(0.5, 0.5), at(endX - 2 * Math.cos(turn), endZ + 0.5 - 2 * Math.sin(turn)), CorridorSearch.Outcome.TARGET);
            assertTrue(corridor.turnCount() <= 3, angle + "°: " + corridor.turnCount() + " turns: " + describe(corridor));
            assertEquals(angle, totalTurn(corridor), 8, angle + "°");
        }
    }

    @Test
    void backsOutOfADeadEnd() {
        // A side tunnel heads straight for the other end, but stops short; the way round is further on.
        var world = new World((x, y, z) -> tunnel(0, 0.5, 120, 0.5, 120, 80.5, 40, 80.5).test(x, y, z) || tunnel(40, 0.5, 40, 30).test(x, y, z));
        var result = CorridorSearch.find(world, at(0.5, 0.5), at(40.5, 80.5), ENV);
        var corridor = result.corridor();
        assertEquals(CorridorSearch.Outcome.TARGET, result.outcome(), corridor == null ? "none" : describe(corridor));
        assertNotNull(corridor);
        assertEquals(180, totalTurn(corridor), 20, "Round two corners: " + describe(corridor));
    }

    @Test
    void outOfATunnelsMouth() {
        // The hill ends at X 100, where the tunnel comes out into a valley at its floor's level.
        var world = new World((x, z) -> x < 100 ? GROUND : FLOOR, tunnel(0, 0.5, 120, 0.5));
        // Straight in front of the mouth: the direct path goes out of it, so there's no need of another way.
        assertEquals(CorridorSearch.Outcome.NONE, CorridorSearch.find(world, at(0.5, 0.5), at(400.5, 0.5), ENV).outcome());
        // Off to the side: out of the mouth, then on.
        var corridor = find(world, at(0.5, 0.5), at(300.5, 150.5), CorridorSearch.Outcome.MOUTH);
        var mouth = corridor.mouth();
        assertNotNull(mouth);
        assertEquals(100, mouth[0], 1.5);
        assertEquals(0.5, mouth[2], 1.5);
    }

    @Test
    void aCaveWithNoWayOutGivesUpSoon() {
        // A tunnel into a cave 200 blocks across, with no way on to the other end: every ray in the cave runs a long way.
        Open cave = (x, y, z) -> x >= 20 && x < 220 && z >= -100 && z < 100 && y >= FLOOR && y < FLOOR + 30;
        var world = new World((x, y, z) -> cave.test(x, y, z) || tunnel(0, 0.5, 25, 0.5).test(x, y, z));
        var start = System.nanoTime();
        assertEquals(CorridorSearch.Outcome.NONE, CorridorSearch.find(world, at(0.5, 0.5), at(-500.5, 300.5), ENV).outcome());
        var millis = (System.nanoTime() - start) / 1e6;
        assertTrue(millis < 500, "Took " + millis + "ms");
    }

    @Test
    void notFromAnOpenCave() {
        // Nowhere near walls each side: there's no tunnel to follow.
        var world = new World((x, y, z) -> x >= -100 && x < 100 && z >= -100 && z < 100 && y >= FLOOR && y < FLOOR + 8);
        assertEquals(CorridorSearch.Outcome.NONE, CorridorSearch.find(world, at(0.5, 0.5), at(500.5, 300.5), ENV).outcome());
    }

    @Test
    void stopsAtBlocksItDoesntKnow() {
        var tunnel = tunnel(0, 0.5, 100, 0.5, 100, 100);
        var world = new World(tunnel) {
            @Override
            public @Nullable BlockRadioInfo block(int x, int y, int z) {
                return x > 60 ? null : super.block(x, y, z);
            }
        };
        assertEquals(CorridorSearch.Outcome.INCOMPLETE, CorridorSearch.find(world, at(0.5, 0.5), at(100.5, 99.5), ENV).outcome());
        assertTrue(world.unknowns > 0, "Asks for them");
    }

    @Test
    void turnLosses() {
        // Gentle turns are cheap, and right angles dear.
        assertTrue(Corridor.turnLoss(RadioMaterial.ROCK, Math.toRadians(10), 60, 60, 900) < 1);
        assertTrue(Corridor.turnLoss(RadioMaterial.ROCK, Math.toRadians(20), 60, 60, 900) < 2);
        var corner = Corridor.turnLoss(RadioMaterial.ROCK, Math.toRadians(90), 30, 30, 900);
        assertTrue(corner > 30 && corner < 45, "A right angle: " + corner);
        var last = 0.0;
        for (var degrees = 0; degrees <= 110; degrees += 5) {
            var loss = Corridor.turnLoss(RadioMaterial.ROCK, Math.toRadians(degrees), 30, 30, 900);
            assertTrue(loss >= last - 1e-9, "Sharper turns cost more: " + degrees + "°");
            last = loss;
        }
    }
}
