// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.*;

class TunnelGuideTest {
    private static final RadioEnvironment ENV = RadioEnvironment.DEFAULT;
    private static final BlockRadioInfo ROCK = BlockRadioInfo.full(RadioMaterial.ROCK);

    // A tunnel along X through rock, across Z from 0 up to width and up Y from 0 up to height.
    private static TunnelGuide.Probe.Blocks tunnel(int width, int height) {
        return (x, y, z) -> z >= 0 && z < width && y >= 0 && y < height ? BlockRadioInfo.AIR : ROCK;
    }

    /**
     * The attenuation Emslie et al. give for a tunnel of stone, with an upright antenna.
     *
     * @param width        How wide it is, in metres.
     * @param height       How tall it is, in metres.
     * @param frequencyMHz The frequency, in MHz.
     * @return The attenuation, in dB per metre.
     */
    private static double attenuation(double width, double height, double frequencyMHz) {
        var terms = RadioMaterial.ROCK.waveguideTerms(frequencyMHz);
        var wavelength = RadioMath.wavelength(frequencyMHz);
        return 4.343 * wavelength * wavelength * (terms[0] / (height * height * height) + terms[1] / (width * width * width));
    }

    @Test
    void stoneWallTerms() {
        // ε' = 5.24 with a little loss: about ε'/√(ε'-1) and 1/√(ε'-1).
        var terms = RadioMaterial.ROCK.waveguideTerms(800);
        assertEquals(2.55, terms[0], 0.03);
        assertEquals(0.48, terms[1], 0.01);
        assertArrayEquals(new double[2], RadioMaterial.METAL.waveguideTerms(800), "Metal guides without loss");
    }

    @Test
    void measuresATunnel() {
        var guide = new TunnelGuide();
        var probe = new TunnelGuide.Probe(tunnel(3, 3), 0, ENV);
        assertTrue(probe.measure(10, 1, 1));
        probe.record(guide, 500);
        assertEquals(500, guide.metres());

        // Beyond the breakpoint (9 / 0.375m, at 800MHz), the attenuation applies.
        assertEquals(attenuation(3, 3, 800) * (500 - 9 / RadioMath.wavelength(800)), guide.loss(800), 1e-9);
        // About 7dB a hundred blocks at 800MHz, 1.4 at 1800MHz.
        assertEquals(0.068, attenuation(3, 3, 800), 0.005);
        assertEquals(0.014, attenuation(3, 3, 1800), 0.002);
    }

    @Test
    void measuresFromAnyBlockOfIt() {
        // The same tunnel whichever block of it is measured from.
        for (var y = 0; y < 2; y++) {
            for (var z = 0; z < 5; z++) {
                var guide = new TunnelGuide();
                var probe = new TunnelGuide.Probe(tunnel(5, 2), 0, ENV);
                assertTrue(probe.measure(0, y, z));
                probe.record(guide, 100);
                assertEquals(attenuation(5, 2, 900) * (100 - 25 / RadioMath.wavelength(900)), guide.loss(900), 1e-9);
            }
        }
    }

    @Test
    void theBreakpointLeavesShortTunnelsAlone() {
        var guide = new TunnelGuide();
        var probe = new TunnelGuide.Probe(tunnel(3, 3), 0, ENV);
        assertTrue(probe.measure(0, 1, 1));
        probe.record(guide, 20);
        assertEquals(0, guide.loss(800), "Within 24m of the antenna, the tunnel costs nothing more");
    }

    @Test
    void notATunnel() {
        // Open on one side (no wall within reach), or not known.
        assertFalse(new TunnelGuide.Probe((x, y, z) -> y < 0 || y >= 3 || z < 0 ? ROCK : BlockRadioInfo.AIR, 0, ENV).measure(0, 1, 1));
        assertFalse(new TunnelGuide.Probe((x, y, z) -> z < 0 ? null : BlockRadioInfo.AIR, 0, ENV).measure(0, 1, 1));
        // Walled by leaves, which don't reflect.
        var leaves = BlockRadioInfo.full(RadioMaterial.VEGETATION);
        assertFalse(new TunnelGuide.Probe((x, y, z) -> z >= 0 && z < 3 && y >= 0 && y < 3 ? BlockRadioInfo.AIR : leaves, 0, ENV).measure(0, 1, 1));
    }

    @Test
    void shaftsMeasureAcross() {
        // Straight up a 2x2 shaft: both pairs of walls run along the field.
        TunnelGuide.Probe.Blocks shaft = (x, y, z) -> x >= 0 && x < 2 && z >= 0 && z < 2 ? BlockRadioInfo.AIR : ROCK;
        var guide = new TunnelGuide();
        var probe = new TunnelGuide.Probe(shaft, 1, ENV);
        assertTrue(probe.measure(0, 50, 1));
        probe.record(guide, 100);
        var terms = RadioMaterial.ROCK.waveguideTerms(2400);
        var wavelength = RadioMath.wavelength(2400);
        var expected = 4.343 * wavelength * wavelength * 2 * terms[1] / 8 * (100 - 4 / wavelength);
        assertEquals(expected, guide.loss(2400), 1e-9);
    }

    @Test
    void guidesWhenMostOfTheLinkIsInATunnel() {
        var guide = new TunnelGuide();
        var probe = new TunnelGuide.Probe(tunnel(3, 3), 0, ENV);
        assertTrue(probe.measure(0, 1, 1));
        probe.record(guide, 60);
        assertTrue(guide.guides(100));
        assertFalse(guide.guides(200));
    }

    @Test
    void mainAxis() {
        assertEquals(0, TunnelGuide.mainAxis(10, 2, -3));
        assertEquals(2, TunnelGuide.mainAxis(-3, 2, -10));
        assertEquals(1, TunnelGuide.mainAxis(3, -20, 10));
        // The same either way along a ray.
        assertEquals(TunnelGuide.mainAxis(5, 1, 5), TunnelGuide.mainAxis(-5, -1, -5));
    }
}
