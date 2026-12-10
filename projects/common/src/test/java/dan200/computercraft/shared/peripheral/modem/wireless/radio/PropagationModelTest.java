// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.statistics.Statistics;
import org.jspecify.annotations.Nullable;
import org.junit.jupiter.api.Test;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.function.IntBinaryOperator;

import static org.junit.jupiter.api.Assertions.*;

public class PropagationModelTest {
    private static final int GROUND = 64;
    private static final double VHF = 150, UHF = 2400, CELLULAR = 1800;
    private static final RadioEnvironment ENV = RadioEnvironment.DEFAULT;

    /** A link budget which reaches exactly 1024 blocks over flat ground on VHF. */
    private static final double BUDGET = ENV.flatGroundLoss(1024, VHF);

    @Test
    public void flatGroundMatchesCalibration() {
        var terrain = new FakeTerrain((x, z) -> GROUND);
        var link = evaluate(terrain, 0, 0, 1024, VHF);

        assertEquals(BUDGET, link.loss(), 0.5, "Ground level antennas 1024 blocks apart are right at the edge");
        assertEquals(0, link.through(), 1e-9);
    }

    @Test
    public void heightIncreasesRange() {
        var terrain = new FakeTerrain((x, z) -> GROUND);
        var low = evaluate(terrain, 0, 0, 2048, VHF);
        var high = PropagationModel.evaluate(0.5, GROUND + 30, 0.5, 2048.5, GROUND + 30, 0.5, VHF, BUDGET, ENV, terrain);

        assertTrue(low.loss() > BUDGET, "Ground level antennas should not reach 2048 blocks");
        assertTrue(high.loss() < BUDGET, "Antennas on 30m towers should: " + high.loss());
    }

    @Test
    public void hillDiffracts() {
        var flat = new FakeTerrain((x, z) -> GROUND);
        // A 40-block high, 100-block wide ridge in the middle of the path.
        var hill = new FakeTerrain((x, z) -> x >= 450 && x < 550 ? GROUND + 40 : GROUND);

        var clear = evaluate(flat, 0, 0, 1000, VHF);
        var blocked = evaluate(hill, 0, 0, 1000, VHF);

        assertTrue(blocked.diffracted(), "Signal should go over the hill, not through it");
        assertTrue(blocked.diffraction() > 15, "Hill should cost a fair amount: " + blocked.diffraction());
        assertEquals(clear.baseLoss(), blocked.baseLoss(), 1e-6);
        assertTrue(blocked.loss() > clear.loss());
    }

    @Test
    public void higherFrequencyDiffractsWorse() {
        var hill = new FakeTerrain((x, z) -> x >= 450 && x < 550 ? GROUND + 40 : GROUND);
        var vhf = evaluate(hill, 0, 0, 1000, VHF);
        var uhf = evaluate(hill, 0, 0, 1000, UHF);
        assertTrue(uhf.diffraction() > vhf.diffraction());
    }

    @Test
    public void wallNearAntennaAttenuates() {
        // A single block thick, very tall rock wall 10 blocks from the transmitter, so going over it is expensive.
        var terrain = new FakeTerrain((x, z) -> x == 10 ? GROUND + 200 : GROUND);
        terrain.solid = (x, y, z) -> x == 10 && y < GROUND + 200 ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;

        var link = evaluate(terrain, 0, 0, 100, VHF);
        assertFalse(link.diffracted(), "Signal should go through the wall");
        assertEquals(RadioMaterial.ROCK.attenuation(VHF), link.through(), 0.5);
    }

    @Test
    public void woodIsCheaperThanRock() {
        var rock = new FakeTerrain((x, z) -> x == 10 ? GROUND + 200 : GROUND);
        rock.solid = (x, y, z) -> x == 10 && y < GROUND + 200 ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;
        var wood = new FakeTerrain((x, z) -> x == 10 ? GROUND + 200 : GROUND);
        wood.solid = (x, y, z) -> x == 10 && y < GROUND + 200 ? BlockRadioInfo.full(RadioMaterial.WOOD) : null;

        assertTrue(evaluate(wood, 0, 0, 100, UHF).loss() < evaluate(rock, 0, 0, 100, UHF).loss());
    }

    @Test
    public void plantsCostATenthOfLeaves() {
        // Unloaded chunks with a canopy's top block of leaves, or plants (grass, crops), one block above the ground,
        // which the link runs through all the way.
        var leaves = new FakeTerrain((x, z) -> GROUND);
        leaves.surface = (x, z) -> GROUND + 2;
        leaves.loaded = (x, z) -> false;
        var plants = new FakeTerrain((x, z) -> GROUND);
        plants.surface = (x, z) -> GROUND + 2;
        plants.canopy = (x, z) -> GROUND;
        plants.loaded = (x, z) -> false;

        var throughLeaves = evaluate(leaves, 0, 0, 200, UHF).through();
        var throughPlants = evaluate(plants, 0, 0, 200, UHF).through();
        // Leaves' loss is capped (LinkPath#vegetationLoss): compare what they'd cost uncapped.
        var most = LinkPath.maxVegetationLoss(UHF);
        var uncapped = -most * Math.log(1 - throughLeaves / most);
        assertTrue(uncapped > 50, "200 blocks of leaves should cost a lot: " + uncapped);
        assertEquals(LinkPath.vegetationLoss(uncapped * BlockRadioInfo.NON_SOLID_FILL, UHF), throughPlants, 0.01 * throughLeaves);
    }

    @Test
    public void crownsAreMostlyAirBelowTheirTop() {
        // Where only heights are known: leaves at a canopy's top, thinning to a fifth four blocks down.
        assertEquals(1, PropagationModel.guessBlock(71, GROUND, 72, 72).fill(), 1e-6);
        assertEquals(0.9, PropagationModel.guessBlock(70, GROUND, 72, 72).fill(), 1e-6);
        assertEquals(0.2, PropagationModel.guessBlock(GROUND, GROUND, 72, 72).fill(), 1e-6);
        assertEquals(RadioMaterial.VEGETATION, PropagationModel.guessBlock(GROUND, GROUND, 72, 72).material());
        assertEquals(RadioMaterial.ROCK, PropagationModel.guessBlock(GROUND - 1, GROUND, 72, 72).material());
        assertEquals(BlockRadioInfo.AIR, PropagationModel.guessBlock(72, GROUND, 72, 72));

        // So a link a block above the ground of a forest 8 blocks tall goes mostly between the trunks.
        var forest = new FakeTerrain((x, z) -> GROUND);
        forest.surface = (x, z) -> GROUND + 8;
        forest.loaded = (x, z) -> false;
        var low = evaluate(forest, 0, 0, 100, UHF).through();
        var high = PropagationModel.evaluate(0.5, GROUND + 7.5, 0.5, 100.5, GROUND + 7.5, 0.5, UHF, BUDGET + 200, ENV, forest).through();
        assertTrue(low < 0.5 * high, "Beneath the crowns (" + low + ") should cost far less than through their tops (" + high + ")");
    }

    @Test
    public void leavesCostAtMostWhatP833Measured() {
        // A forest's top block of leaves, all the way along links of 20 and 2000 blocks.
        var forest = new FakeTerrain((x, z) -> GROUND);
        forest.surface = (x, z) -> GROUND + 2;
        forest.loaded = (x, z) -> false;
        var most = LinkPath.maxVegetationLoss(UHF);
        var leaves = RadioMaterial.VEGETATION.attenuation(UHF);

        var near = evaluate(forest, 0, 0, 20, UHF).through();
        assertEquals(LinkPath.vegetationLoss(18 * leaves, UHF), near, 0.05 * near, "A short stretch costs about its attenuation");
        assertTrue(near > 0.8 * 18 * leaves, "A short stretch costs about its attenuation: " + near);

        var far = evaluate(forest, 0, 0, 2000, UHF).through();
        assertTrue(far <= most + 1e-9, "Leaves cost at most " + most + ": " + far);
        assertTrue(far > 0.99 * most, "A long stretch costs nearly the most: " + far);
    }

    @Test
    public void buriedAntennaIsCutOff() {
        // The transmitter sits 30 blocks underground; everything in that column above it is rock.
        var terrain = new FakeTerrain((x, z) -> GROUND);
        terrain.solid = (x, y, z) -> y < GROUND ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;

        var link = PropagationModel.evaluate(0.5, GROUND - 30, 0.5, 200.5, GROUND + 1, 0.5, VHF, BUDGET, ENV, terrain);
        assertTrue(link.loss() > BUDGET, "Signal should not escape 30 blocks of rock: " + link);
    }

    @Test
    public void shallowAntennaGetsThrough() {
        var terrain = new FakeTerrain((x, z) -> GROUND);
        terrain.solid = (x, y, z) -> y < GROUND ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;

        // Two blocks under the surface, transmitting straight up to a receiver above it.
        var link = PropagationModel.evaluate(0.5, GROUND - 2, 0.5, 0.5, GROUND + 40, 0.5, VHF, BUDGET, ENV, terrain);
        assertTrue(link.loss() < BUDGET, "Signal should escape two blocks of rock: " + link);
    }

    @Test
    public void bunkerEscapesUpwards() {
        // The transmitter is three blocks under the surface, and the receiver is far away at ground level, so the
        // straight line between them runs through rock. The signal should instead escape through the ceiling.
        var terrain = new FakeTerrain((x, z) -> GROUND);
        terrain.solid = (x, y, z) -> y < GROUND ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;

        var link = PropagationModel.evaluate(0.5, GROUND - 3, 0.5, 500.5, GROUND + 1, 0.5, VHF, BUDGET + 100, ENV, terrain);
        assertTrue(link.diffracted(), "Signal should go up and over: " + link);
        assertEquals(2 * RadioMaterial.ROCK.attenuation(VHF), link.over() - link.diffraction(), 0.5);
    }

    @Test
    public void longTunnelCarriesSignal() {
        // A straight tunnel, 3 wide and 5 tall, 50 blocks underground. The link is much longer than the block radius,
        // so this relies on walking the real blocks in the middle too.
        var terrain = tunnel(300, 3, 5);
        var link = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 300.5, GROUND + 0.5, 0.5, CELLULAR, BUDGET, ENV, terrain);

        assertTrue(link.through() < 2, "Nothing in the way, and the tunnel guides it: " + link);
        assertTrue(link.loss() < BUDGET, "Signal should reach the end of the tunnel: " + link);
    }

    @Test
    public void unloadedTunnelIsSolid() {
        // If the middle of the tunnel isn't loaded, all we know is that it's underground, so we assume it's rock.
        var terrain = tunnel(300, 3, 5);
        terrain.loaded = (x, z) -> x < 100 || x > 200;
        var link = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 300.5, GROUND + 0.5, 0.5, CELLULAR, BUDGET, ENV, terrain);

        assertTrue(link.loss() > BUDGET, "Signal should not get through 100 blocks of (presumed) rock: " + link);
    }

    @Test
    public void narrowTunnelsCarryHighFrequencies() {
        // A tunnel 1 wide and 2 tall guides 2.6GHz well, and 800MHz badly (TunnelGuide: about 0.5dB a block).
        var path = PropagationModel.trace(0.5, GROUND + 0.5, 0.5, 300.5, GROUND + 0.5, 0.5, BUDGET + 200, ENV, tunnel(300, 1, 2));
        var low = path.evaluate(800);
        var high = path.evaluate(2600);
        assertTrue(low.through() > 100, "800MHz: " + low);
        assertTrue(high.through() > 5 && high.through() < 20, "2.6GHz: " + high);
    }

    @Test
    public void wideTunnelsGuideAsFreeSpace() {
        // Along a tunnel, distance costs what it does in free space, not as near flat ground (the two-ray model).
        var link = PropagationModel.evaluate(
            0.5, GROUND + 2.5, 0.5, 2000.5, GROUND + 2.5, 0.5, 1800, BUDGET + 200, ENV, tunnel(2000, 5, 5)
        );
        assertEquals(RadioMath.freeSpaceLoss(2000, 1800), link.baseLoss(), 1e-6);
        assertTrue(link.through() > 1 && link.through() < 10, "The tunnel's walls cost a few dB: " + link);
        assertTrue(link.loss() < ENV.flatGroundLoss(2000, 1800) - 5, "Better than over flat ground: " + link);
    }

    @Test
    public void wideTunnelsReachFurtherThanFlatGround() {
        // 4km over flat ground loses 132dB, more than this budget; along a tunnel 5 wide, about 118dB. The walks must not
        // give up on the link for what it would lose over the ground.
        var budget = 130;
        assertTrue(ENV.flatGroundLoss(4000, 2600) > budget);
        var link = PropagationModel.evaluate(
            0.5, GROUND + 2.5, 0.5, 4000.5, GROUND + 2.5, 0.5, 2600, budget, ENV, tunnel(4000, 5, 5)
        );
        assertTrue(link.loss() < budget - 5, "Should reach the end of the tunnel: " + link);
    }

    @Test
    public void tunnelsAreReciprocal() {
        var terrain = tunnel(500, 3, 3);
        for (var frequency : new double[]{ 450, 900, 2100 }) {
            var there = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 500.5, GROUND + 1.5, 0.5, frequency, BUDGET + 200, ENV, terrain);
            var back = PropagationModel.evaluate(500.5, GROUND + 1.5, 0.5, 0.5, GROUND + 1.5, 0.5, frequency, BUDGET + 200, ENV, terrain);
            assertEquals(there.loss(), back.loss(), 0.1, frequency + "MHz");
        }
    }

    @Test
    public void nothingIsATunnelBeneathACeiling() {
        // In the Nether, the heights are the ceiling's, so every radio would seem to be below the ground.
        var terrain = tunnel(300, 3, 3);
        assertTrue(PropagationModel.isEnclosed(terrain, 0.5, GROUND + 1.5, 0.5));
        terrain.ceiling = GROUND + 50;
        assertFalse(PropagationModel.isEnclosed(terrain, 0.5, GROUND + 1.5, 0.5));
        assertFalse(PropagationModel.isEnclosed(terrain, 0.5, GROUND + 60.5, 0.5), "Above the ceiling, there's nothing above");
    }

    @Test
    public void aRadioIndoorsDoesntWalkLinksOutOfReach() {
        // Under a roof, 20km from the other radio across flat ground: lost over the ground (160dB), though not in free
        // space. Only a link mostly below the ground may run along a tunnel, and be walked as if in free space.
        var terrain = new FakeTerrain((x, z) -> x >= -3 && x <= 3 && z >= -3 && z <= 3 ? GROUND + 5 : GROUND);
        // A room, with a roof of planks.
        terrain.solid = (x, y, z) -> {
            if (x < -3 || x > 3 || z < -3 || z > 3 || y < GROUND) return null;
            return y == GROUND + 4 ? BlockRadioInfo.built(RadioMaterial.WOOD) : BlockRadioInfo.AIR;
        };
        assertTrue(PropagationModel.isEnclosed(terrain, 0.5, GROUND + 1.5, 0.5));
        assertFalse(PropagationModel.isUnderground(terrain, 0.5, GROUND + 1.5, 0.5));
        var path = PropagationModel.trace(0.5, GROUND + 1.5, 0.5, 20000.5, GROUND + 1.5, 0.5, 130, ENV, terrain);
        assertFalse(path.walked());
    }

    /**
     * Tunnels 3 wide and 3 tall, 50 blocks underground, along the segments between some points {@code (x, z)}.
     *
     * @param points The points.
     * @return The terrain.
     */
    private static FakeTerrain tunnels(double... points) {
        var terrain = new FakeTerrain((x, z) -> GROUND + 50);
        terrain.solid = (x, y, z) -> {
            if (y < GROUND || y >= GROUND + 3) return null;
            for (var i = 0; i + 3 < points.length; i += 2) {
                var ax = points[i];
                var az = points[i + 1];
                var dx = points[i + 2] - ax;
                var dz = points[i + 3] - az;
                var t = Math.clamp(((x + 0.5 - ax) * dx + (z + 0.5 - az) * dz) / (dx * dx + dz * dz), 0, 1);
                if (Math.hypot(x + 0.5 - (ax + t * dx), z + 0.5 - (az + t * dz)) <= 1.5) return BlockRadioInfo.AIR;
            }
            return null;
        };
        return terrain;
    }

    @Test
    public void tunnelsCarryRoundTheirCorners() {
        var terrain = tunnels(0, 0.5, 300, 0.5, 300, 300);
        var link = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 300.5, GROUND + 1.5, 290.5, CELLULAR, BUDGET + 200, ENV, terrain);
        // Straight through, it's 400 blocks of rock; round the corner, free space over 590m, the tunnel's walls, and the
        // corner.
        assertTrue(link.corridor() < link.through(), "Round the corner: " + link);
        var length = RadioMath.freeSpaceLoss(590, CELLULAR);
        assertTrue(link.loss() > length + 30 && link.loss() < length + 60, "A right angle costs 30-60dB: " + link);
    }

    @Test
    public void tunnelsAreReciprocalRoundTheirCorners() {
        var terrain = tunnels(0, 0.5, 300, 0.5, 300, 300);
        for (var frequency : new double[]{ 450, 1800 }) {
            var there = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 300.5, GROUND + 1.5, 290.5, frequency, BUDGET + 200, ENV, terrain);
            var back = PropagationModel.evaluate(300.5, GROUND + 1.5, 290.5, 0.5, GROUND + 1.5, 0.5, frequency, BUDGET + 200, ENV, terrain);
            assertEquals(there.loss(), back.loss(), 1e-6, frequency + "MHz");
        }
    }

    @Test
    public void gentleBendsCostLittle() {
        // The same length of tunnel, straight, and bending by 10° every 100 blocks.
        var straight = tunnels(0, 0.5, 600, 0.5);
        var bends = new double[14];
        var x = 0.0;
        var z = 0.5;
        var heading = 0.0;
        for (var i = 0; i < 7; i++) {
            bends[2 * i] = x;
            bends[2 * i + 1] = z;
            x += 100 * Math.cos(heading);
            z += 100 * Math.sin(heading);
            heading += Math.toRadians(10);
        }
        var bent = tunnels(bends);
        var end = new double[]{ bends[12] - 2 * Math.cos(heading - Math.toRadians(10)), bends[13] - 2 * Math.sin(heading - Math.toRadians(10)) };
        var bentLink = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, end[0], GROUND + 1.5, end[1], CELLULAR, BUDGET + 200, ENV, bent);
        var straightLink = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 598.5, GROUND + 1.5, 0.5, CELLULAR, BUDGET + 200, ENV, straight);
        assertTrue(bentLink.loss() < straightLink.loss() + 10, "Five 10° bends: " + bentLink + " against " + straightLink);
    }

    @Test
    public void outOfATunnelsMouth() {
        // The hill ends at X 100, where the tunnel comes out into a valley at its floor's level.
        var terrain = new FakeTerrain((x, z) -> x < 100 ? GROUND + 50 : GROUND);
        terrain.solid = (x, y, z) -> x >= -1 && x <= 120 && z >= -1 && z <= 1 && y >= GROUND && y < GROUND + 3 ? BlockRadioInfo.AIR : null;

        // In front of the mouth, the straight way goes out of it.
        var ahead = PropagationModel.trace(0.5, GROUND + 1.5, 0.5, 600.5, GROUND + 1.5, 0.5, BUDGET + 200, ENV, terrain);
        assertNull(ahead.corridor());

        // To the side, 400 blocks from the mouth, out of it and round: more the further round.
        double[] side = { 100 + 400 * Math.cos(Math.toRadians(15)), 0.5 + 400 * Math.sin(Math.toRadians(15)) };
        double[] round = { 100 + 400 * Math.cos(Math.toRadians(60)), 0.5 + 400 * Math.sin(Math.toRadians(60)) };
        var aside = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, side[0], GROUND + 1.5, side[1], CELLULAR, BUDGET + 200, ENV, terrain);
        var around = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, round[0], GROUND + 1.5, round[1], CELLULAR, BUDGET + 200, ENV, terrain);
        assertTrue(aside.corridor() < aside.through(), "Out of the mouth: " + aside);
        assertTrue(around.corridor() > aside.corridor() + 10, "Further round the mouth: " + around + " against " + aside);
        // Both ways round the same.
        var back = PropagationModel.evaluate(side[0], GROUND + 1.5, side[1], 0.5, GROUND + 1.5, 0.5, CELLULAR, BUDGET + 200, ENV, terrain);
        assertEquals(aside.loss(), back.loss(), 1e-6);
    }

    @Test
    public void tunnelsDontGuideOpenAir() {
        // The same corridor of air, but in the open: nothing to guide it, and the two-ray model as ever.
        var terrain = new FakeTerrain((x, z) -> GROUND);
        var link = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 2000.5, GROUND + 1.5, 0.5, 1800, BUDGET + 200, ENV, terrain);
        assertEquals(ENV.flatGroundLoss(2000, 1800), link.baseLoss(), 1e-6);
        assertEquals(0, link.through(), 1e-9);
    }

    @Test
    public void wallFarFromAntennasAttenuates() {
        // The same wall as wallNearAntennaAttenuates, but in the middle of a link much longer than the block radius.
        var terrain = new FakeTerrain((x, z) -> x == 300 ? GROUND + 200 : GROUND);
        terrain.solid = (x, y, z) -> x == 300 && y < GROUND + 200 ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;

        var link = evaluate(terrain, 0, 0, 600, VHF);
        assertFalse(link.diffracted(), "Signal should go through the wall");
        assertEquals(RadioMaterial.ROCK.attenuation(VHF), link.through(), 0.5);
    }

    /**
     * A straight tunnel of rock along X, 50 blocks underground, from X -1 to a little beyond {@code length}, from
     * {@link #GROUND} up, and across Z 0.
     *
     * @param length How long it is.
     * @param width  How wide it is.
     * @param height How tall it is.
     * @return The terrain.
     */
    private static FakeTerrain tunnel(int length, int width, int height) {
        var terrain = new FakeTerrain((x, z) -> GROUND + 50);
        var low = -(width - 1) / 2;
        var high = low + width - 1;
        terrain.solid = (x, y, z) -> x >= -1 && x <= length + 2 && z >= low && z <= high && y >= GROUND && y < GROUND + height
            ? BlockRadioInfo.AIR : null;
        return terrain;
    }

    @Test
    public void unknownTerrainIsInterpolated() {
        // We only know the ground near each end; the model should assume it continues flat.
        var terrain = new FakeTerrain((x, z) -> x < 50 || x > 950 ? GROUND : TerrainView.UNKNOWN);
        var known = new FakeTerrain((x, z) -> GROUND);
        assertEquals(evaluate(known, 0, 0, 1000, VHF).loss(), evaluate(terrain, 0, 0, 1000, VHF).loss(), 1e-6);
    }

    @Test
    public void onePathServesEveryFrequency() {
        // A single wooden wall in the middle of the link, beyond the block radius, which the signal goes through.
        var wall = new FakeTerrain((x, z) -> x == 300 ? GROUND + 200 : GROUND);
        wall.solid = (x, y, z) -> x == 300 && y < GROUND + 200 ? BlockRadioInfo.full(RadioMaterial.WOOD) : null;
        var throughWall = PropagationModel.trace(0.5, GROUND + 1, 0.5, 600.5, GROUND + 1, 0.5, BUDGET + 200, ENV, wall);

        // A hill, which it goes over.
        var hill = new FakeTerrain((x, z) -> x >= 450 && x < 550 ? GROUND + 40 : GROUND);
        var overHill = PropagationModel.trace(0.5, GROUND + 1, 0.5, 1000.5, GROUND + 1, 0.5, BUDGET + 200, ENV, hill);

        for (var frequency : new double[]{ VHF, UHF }) {
            var traced = throughWall.evaluate(frequency);
            assertEquals(evaluate(wall, 0, 0, 600, frequency).loss(), traced.loss(), 1e-9);
            assertEquals(RadioMaterial.WOOD.attenuation(frequency), traced.through(), 0.01 * traced.through());

            var diffracted = overHill.evaluate(frequency);
            assertEquals(evaluate(hill, 0, 0, 1000, frequency).loss(), diffracted.loss(), 1e-9);
            assertTrue(diffracted.diffracted());
        }
        assertTrue(overHill.evaluate(UHF).diffraction() > overHill.evaluate(VHF).diffraction());
    }

    @Test
    public void tracingFurtherChangesNothingWithinBudget() {
        // The near trace gives up walking through the hill sooner, but the signal goes over it either way.
        var terrain = new FakeTerrain((x, z) -> x >= 450 && x < 550 ? GROUND + 40 : GROUND);
        var near = PropagationModel.trace(0.5, GROUND + 1, 0.5, 1000.5, GROUND + 1, 0.5, BUDGET + 60, ENV, terrain);
        var far = PropagationModel.trace(0.5, GROUND + 1, 0.5, 1000.5, GROUND + 1, 0.5, BUDGET + 200, ENV, terrain);

        assertTrue(near.evaluate(VHF).loss() < BUDGET + 60, "The link should be within budget: " + near.evaluate(VHF));
        assertEquals(near.evaluate(VHF).loss(), far.evaluate(VHF).loss(), 1e-9);
    }

    @Test
    public void linksTooFarForTheirBudgetAreNotWalked() {
        // Two ground-level modems 5km apart are far beyond each other's reach on flat ground, whatever is in the way.
        var terrain = new FakeTerrain((x, z) -> GROUND);
        var weak = PropagationModel.trace(0.5, GROUND + 1, 0.5, 5000.5, GROUND + 1, 0.5, BUDGET, ENV, terrain);
        assertFalse(weak.walked(), "Distance alone should rule the link out");

        // A much stronger transmitter might still reach, so the same link is walked for that.
        var strong = PropagationModel.trace(0.5, GROUND + 1, 0.5, 5000.5, GROUND + 1, 0.5, BUDGET + 40, ENV, terrain);
        assertTrue(strong.walked());

        // The weak path can't answer for the stronger transmitter, but can for anything weaker.
        assertFalse(weak.serves(VHF, BUDGET + 40));
        assertTrue(weak.serves(VHF, BUDGET - 10));
    }

    @Test
    public void linksWithinBudgetServeStrongerTransmitters() {
        var terrain = new FakeTerrain((x, z) -> GROUND);
        var path = PropagationModel.trace(0.5, GROUND + 1, 0.5, 500.5, GROUND + 1, 0.5, BUDGET, ENV, terrain);
        assertTrue(path.evaluate(VHF).loss() < BUDGET);
        assertTrue(path.serves(VHF, BUDGET + 100), "A link within budget is exact whatever the budget");
    }

    @Test
    public void lostLinksAreLostAtEveryFrequency() {
        // A link traced for one budget, and lost, is lost however well the frequency penetrates.
        var terrain = new FakeTerrain((x, z) -> GROUND);
        terrain.solid = (x, y, z) -> y < GROUND ? BlockRadioInfo.full(RadioMaterial.ROCK) : null;
        var path = PropagationModel.trace(0.5, GROUND - 30, 0.5, 200.5, GROUND + 1, 0.5, BUDGET, ENV, terrain);

        for (var frequency : new double[]{ RadioMaterial.MIN_FREQUENCY, VHF, UHF, RadioMaterial.MAX_FREQUENCY }) {
            assertTrue(path.evaluate(frequency).loss() > BUDGET, "Lost at " + frequency + "MHz: " + path.evaluate(frequency));
        }
    }

    @Test
    public void linksAreReciprocal() {
        var terrain = new FakeTerrain((x, z) -> GROUND + (int) (20 * Math.sin(x / 50.0)) + (x == 30 ? 3 : 0));
        var forward = PropagationModel.evaluate(0.5, GROUND + 25, 0.5, 700.5, GROUND + 30, 0.5, VHF, BUDGET + 100, ENV, terrain);
        var backward = PropagationModel.evaluate(700.5, GROUND + 30, 0.5, 0.5, GROUND + 25, 0.5, VHF, BUDGET + 100, ENV, terrain);
        assertTrue(forward.diffraction() > 0, "Hills should intrude on the Fresnel zone: " + forward);
        assertEquals(forward.loss(), backward.loss(), 1.0);
    }

    /**
     * The Nether, more or less: a ceiling whose top is at Y 128, five blocks thick, with open space beneath it.
     *
     * @return The terrain.
     */
    private static FakeTerrain cavern() {
        var terrain = new FakeTerrain((x, z) -> 128);
        terrain.ceiling = 128;
        terrain.solid = (x, y, z) -> y >= 123 && y < 128 ? BlockRadioInfo.full(RadioMaterial.ROCK) : BlockRadioInfo.AIR;
        return terrain;
    }

    @Test
    public void unloadedSpaceBeneathACeilingIsMostlyOpen() {
        // Heights beneath a ceiling are the ceiling's, so say nothing about what's in the 800 blocks we can't see.
        var terrain = cavern();
        terrain.loaded = (x, z) -> x < 100 || x >= 900;
        var link = PropagationModel.evaluate(0.5, 60.5, 0.5, 1000.5, 60.5, 0.5, VHF, BUDGET + 200, ENV, terrain);

        var expected = RadioMaterial.ROCK.attenuation(VHF) * ENV.ceilingUnknownFill() * 800;
        assertEquals(expected, link.through(), expected * 0.02, "Unloaded space should cost a little for each block");
        assertFalse(link.diffracted(), "There's nothing to go over");

        // Seen as it is, it's open.
        terrain.loaded = (x, z) -> true;
        var open = PropagationModel.evaluate(0.5, 60.5, 0.5, 1000.5, 60.5, 0.5, VHF, BUDGET + 200, ENV, terrain);
        assertEquals(0, open.through(), 1e-9);
        assertEquals(open.baseLoss(), link.baseLoss(), 1e-9);

        // Without a ceiling, the same heights mean solid rock all the way.
        terrain.ceiling = TerrainView.UNKNOWN;
        terrain.loaded = (x, z) -> x < 100 || x >= 900;
        var buried = PropagationModel.evaluate(0.5, 60.5, 0.5, 1000.5, 60.5, 0.5, VHF, BUDGET + 200, ENV, terrain);
        assertTrue(link.loss() < BUDGET + 200, "The signal should get through unloaded space: " + link.loss());
        assertTrue(buried.loss() > BUDGET + 200, "But not through that much rock: " + buried.loss());
    }

    @Test
    public void nothingGoesOverACeiling() {
        // A wall from floor to ceiling. In the open, the signal would go over it.
        var terrain = cavern();
        var wall = terrain.solid;
        terrain.solid = (x, y, z) -> x >= 450 && x < 550 ? BlockRadioInfo.full(RadioMaterial.ROCK) : wall.get(x, y, z);
        var link = PropagationModel.evaluate(0.5, 60.5, 0.5, 1000.5, 60.5, 0.5, VHF, BUDGET + 200, ENV, terrain);

        assertFalse(link.diffracted());
        assertEquals(Double.POSITIVE_INFINITY, link.over());
        assertTrue(link.loss() > BUDGET + 200, "A hundred blocks of rock should block the signal: " + link.loss());
    }

    @Test
    public void aboveACeilingIsOpenGround() {
        var terrain = cavern();
        terrain.loaded = (x, z) -> x < 100 || x >= 900;
        var link = PropagationModel.evaluate(0.5, 129, 0.5, 1024.5, 129, 0.5, VHF, BUDGET + 200, ENV, terrain);

        assertEquals(BUDGET, link.loss(), 0.5, "Antennas on the ceiling reach as far as on any flat ground");
        assertEquals(0, link.through(), 1e-9);
    }

    @Test
    public void anUnloadedCeilingStillBlocks() {
        // From beneath the ceiling to above it, through chunks which aren't loaded.
        var terrain = cavern();
        terrain.loaded = (x, z) -> false;
        var link = PropagationModel.evaluate(0.5, 100.5, 0.5, 40.5, 140.5, 0.5, VHF, BUDGET + 200, ENV, terrain);

        // The ray climbs a block for each block along, so is in the ceiling's five blocks for about seven.
        var rock = RadioMaterial.ROCK.attenuation(VHF);
        assertTrue(link.through() > rock * 5, "The ceiling should cost as much as rock: " + link.through());
        assertTrue(link.through() < rock * 12, "The space beneath it shouldn't: " + link.through());
    }

    @Test
    public void builtWallsLoseLessThanNaturalRock() {
        // The same wall as above, of cobblestone rather than stone: it stands for a wall a third of a metre thick.
        var terrain = new FakeTerrain((x, z) -> x == 10 ? GROUND + 200 : GROUND);
        terrain.solid = (x, y, z) -> x == 10 && y < GROUND + 200 ? BlockRadioInfo.built(RadioMaterial.ROCK) : null;

        var link = evaluate(terrain, 0, 0, 100, VHF);
        assertFalse(link.diffracted(), "Signal should go through the wall");
        assertEquals(ENV.builtLossScale() * RadioMaterial.ROCK.attenuation(VHF), link.through(), 0.2);

        var unscaled = new RadioEnvironment(1, 1, 0, true, 2, 1, 1, true, 64, 512, 0.02);
        var full = PropagationModel.evaluate(0.5, GROUND + 1.5, 0.5, 100.5, GROUND + 1.5, 0.5, VHF, BUDGET + 200, unscaled, terrain);
        assertEquals(RadioMaterial.ROCK.attenuation(VHF), full.through(), 0.5);
    }

    @Test
    public void wallsReflectAsFresnelSays() {
        // Concrete head-on loses about 8dB, a glancing reflection almost nothing, metal nothing; air doesn't reflect.
        assertEquals(8, RadioMaterial.ROCK.reflectionLoss(800, 1), 1);
        assertTrue(RadioMaterial.ROCK.reflectionLoss(800, 0.02) < 0.5);
        assertTrue(RadioMaterial.WOOD.reflectionLoss(800, 1) > RadioMaterial.ROCK.reflectionLoss(800, 1), "Wood reflects less");
        assertEquals(0, RadioMaterial.METAL.reflectionLoss(800, 1), 1e-9);
        assertEquals(Double.POSITIVE_INFINITY, RadioMaterial.AIR.reflectionLoss(800, 1));
        assertEquals(Double.POSITIVE_INFINITY, RadioMaterial.VEGETATION.reflectionLoss(800, 1));
    }

    /**
     * A house: built stone walls from the ground to {@code top}, a wooden roof above, and air inside.
     *
     * @param x0  Its first column along X.
     * @param x1  Its last column along X.
     * @param z0  Its first column along Z.
     * @param z1  Its last column along Z.
     * @param top The height of the top of its walls.
     */
    private record House(int x0, int x1, int z0, int z1, int top) {
        boolean covers(int x, int z) {
            return x >= x0 && x <= x1 && z >= z0 && z <= z1;
        }

        @Nullable BlockRadioInfo block(int x, int y, int z) {
            if (!covers(x, z) || y < GROUND || y > top + 1) return null;
            if (y == top + 1) return BlockRadioInfo.built(RadioMaterial.WOOD);
            var edge = x == x0 || x == x1 || z == z0 || z == z1;
            return edge ? BlockRadioInfo.built(RadioMaterial.ROCK) : BlockRadioInfo.AIR;
        }
    }

    /**
     * Flat ground with houses on it.
     *
     * @param houses The houses.
     * @return The terrain.
     */
    private static FakeTerrain houses(List<House> houses) {
        var terrain = new FakeTerrain((x, z) -> {
            for (var house : houses) {
                if (house.covers(x, z)) return house.top() + 2;
            }
            return GROUND;
        });
        terrain.solid = (x, y, z) -> {
            for (var house : houses) {
                var block = house.block(x, y, z);
                if (block != null) return block;
            }
            return null;
        };
        return terrain;
    }

    /**
     * A cell on a 30 block mast, 2.5km away at an angle to a village's streets; and a player with a phone there.
     *
     * @param houses    The village's houses.
     * @param frequency The frequency, in MHz.
     * @param env       The model parameters.
     * @return The link between them.
     */
    private static LinkResult village(List<House> houses, double frequency, RadioEnvironment env) {
        return PropagationModel.evaluate(0.5, GROUND + 30, -1500.5, 2001.5, GROUND + 1.62, 0.5, frequency, BUDGET + 200, env, houses(houses));
    }

    /** The house in the way of the cell, from where the player stands. */
    private static final House IN_THE_WAY = new House(1992, 1999, -8, -1, 68);

    @Test
    public void reflectionsBringTheSignalRoundAHouse() {
        var open = village(List.of(), 800, ENV);
        var behind = village(List.of(IN_THE_WAY), 800, ENV);
        // A neighbour's long wall across the street, which the signal from the cell meets at an angle and reflects off,
        // round the house.
        var neighbour = new House(1984, 1998, 8, 14, 69);
        var reflected = village(List.of(IN_THE_WAY, neighbour), 800, ENV);

        assertEquals(Double.POSITIVE_INFINITY, open.reflected(), "Nothing in the way, nothing to look round: " + open);
        assertEquals(Double.POSITIVE_INFINITY, behind.reflected(), "No wall to reflect off: " + behind);
        assertTrue(behind.loss() > open.loss() + 15, "The house should be in the way: " + behind);
        assertTrue(reflected.reflectionsWin(), "The wall should bring the signal round: " + reflected);
        assertTrue(reflected.loss() < open.loss() + 10, "Nearly as well as in the open: " + open + " / " + reflected);

        // Turned off, it's as if the wall weren't there.
        var off = new RadioEnvironment(1, 1, 0, true, 2, 1, 0.3, false, 64, 512, 0.02);
        assertEquals(village(List.of(IN_THE_WAY), 800, off).loss(), village(List.of(IN_THE_WAY, neighbour), 800, off).loss(), 1e-9);
    }

    @Test
    public void aLoneBlockIsNoMirror() {
        // A single column where the wall was: it covers little of the Fresnel zone, so reflects much less.
        var wall = village(List.of(IN_THE_WAY, new House(1984, 1998, 8, 14, 69)), 800, ENV);
        var column = village(List.of(IN_THE_WAY, new House(1991, 1991, 8, 8, 69)), 800, ENV);
        assertTrue(column.reflected() > wall.reflected() + 8, "A column reflects less than a wall: " + column + " / " + wall);
    }

    @Test
    public void housesNearTheEndsOfLongLinksAreSeen() {
        // A player standing just behind a house, 2km and 8km from a cell on a mast. The profile's samples are 16 blocks
        // apart at 8km, but every block near each end is sampled too, so the house is seen at both.
        for (var distance : new int[]{ 2000, 8000 }) {
            var house = new House(distance - 10, distance - 4, -3, 3, 68);
            var terrain = houses(List.of(house));
            var at = distance + 1.5;
            var low = PropagationModel.evaluate(0.5, GROUND + 30, 0.5, at, GROUND + 1.62, 0.5, 465, BUDGET + 200, ENV, terrain);
            var high = PropagationModel.evaluate(0.5, GROUND + 30, 0.5, at, GROUND + 1.62, 0.5, 2655, BUDGET + 200, ENV, terrain);
            assertTrue(low.diffraction() > 15, distance + " blocks: the house should be in the way: " + low);
            assertTrue(high.diffraction() > low.diffraction(), distance + " blocks: higher frequencies diffract worse: " + low + " / " + high);
        }

        // And their columns are among those whose terrain is needed.
        var columns = new int[]{ 0 };
        PropagationModel.forEachProfileColumn(0.5, 0.5, 8000.5, 0.5, ENV, (i, x, z) -> columns[0]++);
        assertEquals(ENV.maxProfileSamples() + 1 + 2 * ENV.voxelRadius(), columns[0]);
    }

    /** Frequencies across the whole range radios may use, and the bands in between. */
    private static final double[] FREQUENCIES = {
        RadioMaterial.MIN_FREQUENCY, VHF, 450, 800, 1575.42, UHF, 2600, RadioMaterial.MAX_FREQUENCY,
    };

    /**
     * Rolling hills, with a wall of wood or rock across them, or none.
     *
     * @param random Where to get random numbers.
     * @return The terrain.
     */
    private static FakeTerrain randomTerrain(Random random) {
        var big = random.nextDouble() * 40;
        var wide = 20 + random.nextDouble() * 200;
        var small = random.nextDouble() * 15;
        var narrow = 5 + random.nextDouble() * 50;
        var phase = random.nextDouble() * 1000;
        var kind = random.nextInt(4);
        var wallX = random.nextInt(1200) - 300;
        var wallTop = GROUND + random.nextInt(60);
        IntBinaryOperator hills = (x, z) -> GROUND + (int) Math.floor(big * Math.sin((x + phase) / wide) + small * Math.cos((z - phase) / narrow + x / (2 * narrow)));
        var terrain = new FakeTerrain(kind == 0 ? hills : (x, z) -> x == wallX ? Math.max(wallTop, hills.applyAsInt(x, z)) : hills.applyAsInt(x, z));
        if (kind > 0) {
            var material = kind == 1 ? RadioMaterial.WOOD : RadioMaterial.ROCK;
            var block = kind == 3 ? BlockRadioInfo.built(material) : BlockRadioInfo.full(material);
            terrain.solid = (x, y, z) -> x == wallX && y < wallTop ? block : null;
        }
        return terrain;
    }

    /**
     * Two antennas: a few blocks to 1500 apart, above the ground or now and then a little below it.
     *
     * @param tx The first antenna's X position.
     * @param ty The first antenna's Y position.
     * @param tz The first antenna's Z position.
     * @param rx The second antenna's X position.
     * @param ry The second antenna's Y position.
     * @param rz The second antenna's Z position.
     */
    private record Link(double tx, double ty, double tz, double rx, double ry, double rz) {
        static Link random(Random random, TerrainView terrain) {
            var tx = random.nextInt(400) - 200 + 0.5;
            var tz = random.nextInt(400) - 200 + 0.5;
            var angle = random.nextDouble() * 2 * Math.PI;
            var length = 3 + random.nextDouble() * 1500;
            var rx = Math.floor(tx + Math.cos(angle) * length) + 0.5;
            var rz = Math.floor(tz + Math.sin(angle) * length) + 0.5;
            return new Link(tx, height(random, terrain, tx, tz), tz, rx, height(random, terrain, rx, rz), rz);
        }

        private static double height(Random random, TerrainView terrain, double x, double z) {
            var ground = terrain.groundHeight((int) Math.floor(x), (int) Math.floor(z));
            return ground + (random.nextInt(8) == 0 ? -random.nextInt(6) : 1 + random.nextInt(40)) + 0.5;
        }

        LinkPath trace(double budget, TerrainView terrain) {
            return PropagationModel.trace(tx, ty, tz, rx, ry, rz, budget, ENV, terrain);
        }

        LinkPath back(double budget, TerrainView terrain) {
            return PropagationModel.trace(rx, ry, rz, tx, ty, tz, budget, ENV, terrain);
        }
    }

    @Property(tries = 300)
    public void cachedPathsAnswerAsAFreshTraceWould(@ForAll long seed) {
        // The link cache keeps one traced path for each pair of blocks, and answers packets of any frequency and
        // budget from it when it says it serves them.
        var random = new Random(seed);
        var terrain = randomTerrain(random);
        var link = Link.random(random, terrain);
        var traced = BUDGET - 20 + random.nextDouble() * 120;
        var path = link.trace(traced, terrain);
        for (var frequency : FREQUENCIES) {
            var budget = traced - 40 + random.nextDouble() * 120;
            if (!path.serves(frequency, budget)) continue;
            var cached = path.evaluate(frequency).loss();
            var fresh = link.trace(budget, terrain).evaluate(frequency).loss();
            var what = link + " at " + frequency + "MHz, traced for " + traced + ", asked for " + budget;
            assertEquals(fresh <= budget, cached <= budget, "Whether it's heard: " + what + ", " + fresh + " vs " + cached);
            if (fresh <= budget) assertEquals(fresh, cached, 1e-6, what);
        }
    }

    @Property(tries = 300)
    public void reflectedPathsAnswerTheSameEveryWay(@ForAll long seed) {
        // A player in a village, with a house in the way of a cell 200 to 2000 blocks off, and other houses about whose
        // walls the signal may reflect off. Reflected paths are cached as the rest is, and are the same either way round.
        var random = new Random(seed);
        var angle = random.nextDouble() * 2 * Math.PI;
        var length = 200 + random.nextDouble() * 1800;
        double px = 0.5, py = GROUND + 1.62, pz = 0.5;
        var cx = Math.floor(px + Math.cos(angle) * length) + 0.5;
        var cz = Math.floor(pz + Math.sin(angle) * length) + 0.5;
        var cy = GROUND + 5 + random.nextInt(40) + 0.5;

        var houses = new ArrayList<House>();
        var away = 5 + random.nextInt(8);
        var hx = (int) Math.floor(px + Math.cos(angle) * away);
        var hz = (int) Math.floor(pz + Math.sin(angle) * away);
        houses.add(new House(hx - 3, hx + 3, hz - 3, hz + 3, GROUND + 3 + random.nextInt(5)));
        for (var i = 0; i < 5; i++) {
            var x = random.nextInt(48) - 24;
            var z = random.nextInt(48) - 24;
            houses.add(new House(x, x + 2 + random.nextInt(12), z, z + 2 + random.nextInt(12), GROUND + 2 + random.nextInt(6)));
        }
        for (var house : houses) {
            if (house.covers(0, 0)) return;
        }
        var terrain = houses(houses);

        var traced = BUDGET - 10 + random.nextDouble() * 80;
        var path = PropagationModel.trace(cx, cy, cz, px, py, pz, traced, ENV, terrain);
        var back = PropagationModel.trace(px, py, pz, cx, cy, cz, traced, ENV, terrain);
        Statistics.collect(path.reflections().isEmpty() ? "no reflections" : "reflections");
        for (var frequency : FREQUENCIES) {
            var there = path.evaluate(frequency);
            var what = "Seed " + seed + " at " + frequency + "MHz: " + there + " / " + back.evaluate(frequency);
            if (there.loss() <= traced) assertEquals(there.loss(), back.evaluate(frequency).loss(), 1.0, what);

            var budget = traced - 30 + random.nextDouble() * 90;
            if (!path.serves(frequency, budget)) continue;
            var cached = there.loss();
            var fresh = PropagationModel.trace(cx, cy, cz, px, py, pz, budget, ENV, terrain).evaluate(frequency).loss();
            assertEquals(fresh <= budget, cached <= budget, "Whether it's heard: " + what + ", " + fresh + " vs " + cached);
            if (fresh <= budget) assertEquals(fresh, cached, 1e-6, what);
        }
    }

    @Property(tries = 300)
    public void linksAreNumbersWhicheverWayRound(@ForAll long seed) {
        var random = new Random(seed);
        var terrain = randomTerrain(random);
        var link = Link.random(random, terrain);
        var budget = BUDGET + random.nextDouble() * 100;
        var forward = link.trace(budget, terrain);
        var backward = link.back(budget, terrain);
        var lastBase = Double.NEGATIVE_INFINITY;
        for (var frequency : FREQUENCIES) {
            var there = forward.evaluate(frequency);
            var back = backward.evaluate(frequency);
            var what = link + " at " + frequency + "MHz: " + there + " / " + back;
            for (var value : new double[]{ there.loss(), there.baseLoss(), there.through(), there.diffraction() }) {
                assertFalse(Double.isNaN(value), "NaN in " + what);
            }
            assertTrue(there.baseLoss() >= 0 && there.through() >= 0 && there.diffraction() >= 0, "Negative loss in " + what);
            // The direct path loses at least as much as distance alone; reflections and a way along tunnels add their
            // power to it, which can only bring the total below the best of the three by 10log(3).
            var best = Math.min(there.baseLoss(), Math.min(there.reflected(), there.corridor()));
            assertTrue(there.loss() >= best - 10 * Math.log10(3) - 1e-9, "Less loss than distance alone in " + what);
            assertTrue(there.baseLoss() >= lastBase - 1e-9, "Distance costs less at a higher frequency in " + what);
            lastBase = there.baseLoss();
            // The cache answers either way round from one path, so both should agree, at least on whether it's heard.
            if (there.loss() <= budget - 1 || back.loss() <= budget - 1) {
                assertEquals(there.loss(), back.loss(), 1.0, "Not reciprocal: " + what);
            }
        }
    }

    private static LinkResult evaluate(TerrainView terrain, int fromX, int fromZ, int toX, double frequency) {
        return PropagationModel.evaluate(fromX + 0.5, GROUND + 1, fromZ + 0.5, toX + 0.5, GROUND + 1, fromZ + 0.5, frequency, BUDGET + 200, ENV, terrain);
    }

    private static final class FakeTerrain implements TerrainView {
        private final IntBinaryOperator height;
        private final Map<Long, BlockRadioInfo> overrides = new HashMap<>();
        BlockLookup solid = (x, y, z) -> null;
        ColumnTest loaded = (x, z) -> true;
        int ceiling = UNKNOWN;
        /** The surface, if not the ground; and the canopy, if not the surface. */
        @Nullable IntBinaryOperator surface, canopy;

        FakeTerrain(IntBinaryOperator height) {
            this.height = height;
        }

        @Override
        public int groundHeight(int x, int z) {
            return height.applyAsInt(x, z);
        }

        @Override
        public int surfaceHeight(int x, int z) {
            var surface = this.surface;
            return surface == null ? height.applyAsInt(x, z) : surface.applyAsInt(x, z);
        }

        @Override
        public int canopyHeight(int x, int z) {
            var canopy = this.canopy;
            return canopy == null ? surfaceHeight(x, z) : canopy.applyAsInt(x, z);
        }

        @Override
        public int ceilingHeight() {
            return ceiling;
        }

        @Override
        public @Nullable BlockRadioInfo block(int x, int y, int z) {
            if (!loaded.test(x, z)) return null;
            var override = overrides.get(((long) x << 40) ^ ((long) y << 20) ^ z);
            if (override != null) return override;
            var block = solid.get(x, y, z);
            if (block != null) return block;

            var ground = groundHeight(x, z);
            if (ground == UNKNOWN) return null;
            return y < ground ? BlockRadioInfo.full(RadioMaterial.ROCK) : BlockRadioInfo.AIR;
        }
    }

    @FunctionalInterface
    private interface BlockLookup {
        @Nullable
        BlockRadioInfo get(int x, int y, int z);
    }

    @FunctionalInterface
    private interface ColumnTest {
        boolean test(int x, int z);
    }
}
