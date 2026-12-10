// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.jspecify.annotations.Nullable;

/**
 * How much of a link runs along a tunnel, and what the tunnel's walls cost the signal there.
 * <p>
 * A tunnel guides a signal as a hollow waveguide does: what carries furthest is the mode (EH11) which meets the walls at
 * the most glancing angles, and it loses a little at each, more the narrower the tunnel and the longer the wavelength.
 * Its attenuation, for a rectangular tunnel W wide and H tall with an antenna upright (Emslie, Lagace and Strong, 1975;
 * see also Zhang, 2003), is
 * <pre>
 * α = 4.343 λ² (Re(ε/√(ε−1)) / H³ + Re(1/√(ε−1)) / W³)  dB/m
 * </pre>
 * where ε is the walls' complex permittivity. The floor and ceiling, which the electric field meets end on, cost several
 * times what the sides do. So a 3×3 block tunnel of stone loses about 7dB per 100 blocks at 800MHz, and 1.4 at 1800MHz,
 * but a 1×2 one 49dB at 800MHz: narrow tunnels carry high frequencies, and wide ones all of them. Near the transmitter,
 * modes which lose more haven't died away yet, and the signal spreads much as in free space: so the attenuation only
 * counts beyond the breakpoint {@code max(W, H)² / λ} (Zhang's two-slope model).
 * <p>
 * The tunnel is measured where the link's straight ray passes through it: at the open blocks below the ground the ray
 * passes through, by looking out across the ray, both ways along the two axes it runs least along, for the walls
 * (blocks at least half full which reflect) no more than {@link #MAX_PROBE} blocks away. Where all four are found, that
 * stretch of the ray is in a tunnel. Only every {@link #SPACING}th block along the axis the ray runs along most is
 * measured, standing for the ray's {@link #SPACING} blocks from there: a tunnel's walls don't change much from one block
 * to the next, and measuring is most of what tracing a link along a tunnel costs. Which blocks those are depends only on
 * where they are, so the result is the same whichever way round the link is walked. None of it depends on the frequency,
 * so it's recorded once and {@linkplain #loss evaluated} at each frequency, as the rest of a {@link LinkPath} is.
 */
final class TunnelGuide {
    /** How far to look for a tunnel's walls each way, in blocks. A tunnel wider than this guides with next to no loss. */
    static final int MAX_PROBE = 8;

    /** Measure the tunnel at every this many blocks along the ray (see {@link Probe#isSampled}). */
    static final int SPACING = 4;

    /**
     * How much of a link must run along a tunnel for the tunnel to carry it: then distance costs what it does in free
     * space, rather than as over flat ground (the two-ray model), which only holds out in the open.
     */
    static final double GUIDED_FRACTION = 0.5;

    /** How many metres of the ray are in a tunnel. */
    private double metres;
    /** Each material's share of {@code length / H³} (its floor and ceiling), in m⁻². */
    private final double[] ends = new double[RadioMaterial.COUNT];
    /** Each material's share of {@code length / W³} (its sides), in m⁻². */
    private final double[] sides = new double[RadioMaterial.COUNT];
    /** {@code length × max(W, H)²}, for the breakpoint, in m³. */
    private double spread;

    /**
     * Whether the link runs along a tunnel for most of its length, so the tunnel carries it.
     *
     * @param distance The length of the link, in metres.
     * @return Whether it does.
     */
    boolean guides(double distance) {
        return metres >= GUIDED_FRACTION * distance;
    }

    /**
     * How many metres of the link run along a tunnel.
     *
     * @return The length, in metres.
     */
    double metres() {
        return metres;
    }

    /**
     * Whether any of the link runs along a tunnel.
     *
     * @return Whether it does.
     */
    boolean isEmpty() {
        return metres <= 0;
    }

    /**
     * The tunnel's loss at a frequency, beyond what distance costs.
     *
     * @param frequencyMHz The frequency, in MHz.
     * @return The loss, in dB.
     */
    double loss(double frequencyMHz) {
        if (metres <= 0) return 0;
        var wavelength = RadioMath.wavelength(frequencyMHz);
        var terms = RadioMaterial.waveguideTable(frequencyMHz);
        var sum = 0.0;
        for (var i = 0; i < RadioMaterial.COUNT; i++) {
            if (ends[i] != 0) sum += terms[2 * i] * ends[i];
            if (sides[i] != 0) sum += terms[2 * i + 1] * sides[i];
        }
        var breakpoint = spread / metres / wavelength;
        return 4.343 * wavelength * wavelength * sum * Math.max(0, 1 - breakpoint / metres);
    }

    /**
     * The axis a ray runs along most: 0 for X, 1 for Y, 2 for Z.
     *
     * @param dx How far it goes along X.
     * @param dy How far along Y.
     * @param dz How far along Z.
     * @return The axis.
     */
    static int mainAxis(double dx, double dy, double dz) {
        var x = Math.abs(dx);
        var y = Math.abs(dy);
        var z = Math.abs(dz);
        if (y > x && y > z) return 1;
        return x >= z ? 0 : 2;
    }

    /**
     * Where to look for walls. This may be used from any thread, but each probe only from one.
     */
    static final class Probe {
        /** What we know of the blocks. */
        @FunctionalInterface
        interface Blocks {
            /**
             * A block's properties.
             *
             * @param x The block's X position.
             * @param y The block's Y position.
             * @param z The block's Z position.
             * @return Its properties, or {@code null} if we don't know.
             */
            @Nullable
            BlockRadioInfo block(int x, int y, int z);
        }

        private final Blocks blocks;
        private final int main;
        private final double metresPerBlock, metresPerBlockVertical;

        // What the last measure found, along each of the two other axes: how far it is across, and the walls each way.
        private final int[] across = new int[2];
        private final @Nullable RadioMaterial[][] walls = new RadioMaterial[2][2];

        /**
         * Make a probe for a ray.
         *
         * @param blocks The blocks.
         * @param main   The axis the ray runs along most (see {@link #mainAxis}).
         * @param env    The model parameters.
         */
        Probe(Blocks blocks, int main, RadioEnvironment env) {
            this.blocks = blocks;
            this.main = main;
            metresPerBlock = env.metresPerBlock();
            metresPerBlockVertical = env.metresPerBlockVertical();
        }

        /**
         * Whether a block is open space a signal passes through freely, as in a tunnel.
         *
         * @param info The block, if known.
         * @return Whether it's open.
         */
        static boolean isOpen(@Nullable BlockRadioInfo info) {
            return info != null && info.fill() < 0.5f;
        }

        /**
         * Whether to measure the tunnel at a block: only at every {@link #SPACING}th block along the axis the ray runs
         * along most, which then stands for the ray's {@link #SPACING} blocks from there.
         *
         * @param x The block's X position.
         * @param y The block's Y position.
         * @param z The block's Z position.
         * @return Whether to measure it.
         */
        boolean isSampled(int x, int y, int z) {
            return Math.floorMod(main == 0 ? x : main == 1 ? y : z, SPACING) == 0;
        }

        /**
         * Measure the tunnel around an open block: look out across the ray for its walls.
         *
         * @param x The block's X position.
         * @param y The block's Y position.
         * @param z The block's Z position.
         * @return Whether it's in a tunnel: all four walls were found.
         */
        boolean measure(int x, int y, int z) {
            // Across the ray first (X or Z), then up and down; or for a shaft, X and then Z.
            return measure(x, y, z, 0, main == 1 ? 0 : main == 0 ? 2 : 0) && measure(x, y, z, 1, main == 1 ? 2 : 1);
        }

        private boolean measure(int x, int y, int z, int index, int axis) {
            var low = reach(x, y, z, axis, -1);
            if (low < 0) return false;
            walls[index][0] = wall;
            var high = reach(x, y, z, axis, 1);
            if (high < 0) return false;
            walls[index][1] = wall;
            across[index] = low + high + 1;
            return true;
        }

        private @Nullable RadioMaterial wall;

        /**
         * How far across the tunnel was where the probe last {@linkplain #measure measured} it.
         *
         * @param index 0 across the ray (X or Z; or for a shaft, X), 1 up and down (or for a shaft, Z).
         * @return How far across, in blocks.
         */
        int across(int index) {
            return across[index];
        }

        // How many open blocks there are from a block (not counting it) to a wall, one way along an axis, or -1 if there's
        // no wall in reach, or we don't know.
        private int reach(int x, int y, int z, int axis, int step) {
            for (var distance = 1; distance <= MAX_PROBE + 1; distance++) {
                var at = axis == 0 ? blocks.block(x + step * distance, y, z)
                    : axis == 1 ? blocks.block(x, y + step * distance, z)
                    : blocks.block(x, y, z + step * distance);
                if (at == null) return -1;
                if (isOpen(at)) continue;
                if (!at.reflects()) return -1;
                wall = at.material();
                return distance - 1;
            }
            return -1;
        }

        /**
         * Record the stretch of the ray through the block the probe last {@linkplain #measure measured}, as running
         * along the tunnel there.
         *
         * @param guide  Where to record it.
         * @param metres How long the stretch is, in metres.
         */
        void record(TunnelGuide guide, double metres) {
            if (metres <= 0) return;
            guide.metres += metres;

            if (main == 1) {
                // Straight up a shaft: the field runs along all four walls.
                var first = across[0] * metresPerBlock;
                var second = across[1] * metresPerBlock;
                share(guide.sides, walls[0], metres / (first * first * first));
                share(guide.sides, walls[1], metres / (second * second * second));
                guide.spread += metres * Math.max(first, second) * Math.max(first, second);
                return;
            }

            // Along the ground: the first other axis is across it (X or Z), the second up and down.
            var width = across[0] * metresPerBlock;
            var height = across[1] * metresPerBlockVertical;
            share(guide.sides, walls[0], metres / (width * width * width));
            share(guide.ends, walls[1], metres / (height * height * height));
            guide.spread += metres * Math.max(width, height) * Math.max(width, height);
        }

        private static void share(double[] terms, @Nullable RadioMaterial[] walls, double value) {
            for (var wall : walls) {
                if (wall != null) terms[wall.ordinal()] += value / 2;
            }
        }
    }
}
