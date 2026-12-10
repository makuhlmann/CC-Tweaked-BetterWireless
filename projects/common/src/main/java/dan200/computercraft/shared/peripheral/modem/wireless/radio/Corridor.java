// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.jspecify.annotations.Nullable;

/**
 * A way along tunnels from a radio underground: round their bends to the other end of the link, or out of a tunnel's
 * mouth and on from there over the open ground (see {@link CorridorSearch}, which finds it). Like the rest of a
 * {@link LinkPath}, it's geometry: how long it is, what it passes, where it turns and by how much, so it's
 * {@linkplain #loss evaluated} at each frequency.
 * <p>
 * Along the tunnels, distance costs what it does in free space over the whole length of the way, unfolded, and the
 * tunnels' walls what they do as a waveguide (see {@link TunnelGuide}). Each turn costs the better of two things (their
 * powers added):
 * <ul>
 *     <li>
 *         Glancing off the outer wall: Fresnel's coefficient for the wall's material, at half the turn. A tunnel which
 *         bends gently keeps its signal so, about 0.07dB a degree for stone: a long curve through 90° costs some 7dB.
 *         But walls of blocks only turn a signal sharply by facing it at an angle, which they never do: so a turn of
 *         more than {@link #GENTLE_TURN} costs a decibel more for each degree beyond, and so is left to diffraction.
 *     </li>
 *     <li>
 *         Diffracting round the inner corner, as over a knife edge bent through the turn: {@code ν = θ √(2 d₁ d₂ /
 *         (λ (d₁ + d₂)))}, with the legs either side. A right-angled corner with a transmitter 80m before it and a
 *         receiver 10m round it costs 31dB at 455MHz, 34dB at 915MHz and 38dB at 2.45GHz: within what NIOSH measured
 *         for that (Jacksha and Zhou, 2016: 27-47dB for an upright antenna, from 455MHz to 5.8GHz in three tunnels and
 *         mines, with no steady trend with frequency). Nearer the corner, it costs less, as they found too.
 *     </li>
 * </ul>
 * These turn losses are modelled, not fitted to measurements: corners come out within the measured range, but its
 * spread is wide, and its trend with frequency (if any) isn't what the model's is. Gentle bends weren't measured.
 * <p>
 * A way out of a tunnel's mouth goes on over the open ground as any other link does, from the mouth: that part's loss
 * is its own path's ({@link #outside}), as if the signal started at the mouth, plus the spreading it did along the
 * tunnel before it got there ({@code 20 log((d_tunnel + d_outside) / d_outside)}), plus what it takes to turn from the
 * tunnel's way out towards the other end: diffraction round the mouth's rim, which is nothing for a radio straight in
 * front of it.
 */
final class Corridor {
    /** The sharpest turn a tunnel's walls make by glancing reflection alone. */
    static final double GENTLE_TURN = Math.toRadians(30);

    /** How much more each degree of a turn beyond {@link #GENTLE_TURN} costs the glancing path, in dB. */
    private static final double SHARP_TURN_LOSS = 1;

    private final double metres;
    private final double[] materials;
    private final TunnelGuide guide;
    private final double[] turns;
    private final RadioMaterial[] walls;
    private final double @Nullable [] mouth;
    private final double lastLeg;
    private final double mouthWidth;
    private final double @Nullable [] lastDirection;

    private final @Nullable LinkPath outside;
    private final double outsideMetres;
    private final double mouthTurn;

    /** The places the way turns at, from its start to its end, in blocks: to see where it goes. */
    private double[][] path = new double[0][];

    /**
     * Create a way along tunnels.
     *
     * @param metres        How long it is along the tunnels, in metres.
     * @param materials     How many metres of each material it passes through, scaled as {@link LinkPath} has them.
     * @param guide         What the tunnels' walls cost it.
     * @param turns         Each turn: the angle it turns through (radians), and the legs before and after it (metres).
     * @param walls         What the wall at each turn is made of.
     * @param mouth         Where it comes out of a tunnel's mouth, in blocks, or {@code null} if it reaches the other end
     *                      along the tunnels.
     * @param lastLeg       How long the leg out of the mouth is, in metres.
     * @param mouthWidth    How wide the tunnel is at the mouth, across the way out, in metres.
     * @param lastDirection Which way the leg out of the mouth runs: a unit vector, in metres.
     */
    Corridor(
        double metres, double[] materials, TunnelGuide guide, double[] turns, RadioMaterial[] walls, double @Nullable [] mouth,
        double lastLeg, double mouthWidth, double @Nullable [] lastDirection
    ) {
        this(metres, materials, guide, turns, walls, mouth, lastLeg, mouthWidth, lastDirection, null, 0, 0);
    }

    private Corridor(
        double metres, double[] materials, TunnelGuide guide, double[] turns, RadioMaterial[] walls, double @Nullable [] mouth,
        double lastLeg, double mouthWidth, double @Nullable [] lastDirection, @Nullable LinkPath outside, double outsideMetres,
        double mouthTurn
    ) {
        this.metres = metres;
        this.materials = materials;
        this.guide = guide;
        this.turns = turns;
        this.walls = walls;
        this.mouth = mouth;
        this.lastLeg = lastLeg;
        this.mouthWidth = mouthWidth;
        this.lastDirection = lastDirection;
        this.outside = outside;
        this.outsideMetres = outsideMetres;
        this.mouthTurn = mouthTurn;
    }

    /**
     * Remember the places the way turns at.
     *
     * @param path The places, from its start to its end, in blocks.
     * @return This way.
     */
    Corridor along(double[][] path) {
        this.path = path;
        return this;
    }

    /**
     * The places the way turns at.
     *
     * @return The places, from its start to its end, in blocks.
     */
    double[][] path() {
        return path;
    }

    /**
     * Where the way comes out of a tunnel's mouth.
     *
     * @return The mouth's position, in blocks, or {@code null} if the way reaches the other end along the tunnels.
     */
    double @Nullable [] mouth() {
        return mouth;
    }

    /**
     * How long the way is along the tunnels.
     *
     * @return The length, in metres.
     */
    double metres() {
        return metres;
    }

    /**
     * How many turns the way makes.
     *
     * @return The number of turns.
     */
    int turnCount() {
        return turns.length / 3;
    }

    /**
     * The angle of one of the turns.
     *
     * @param turn Which turn.
     * @return The angle it turns through, in radians.
     */
    double turn(int turn) {
        return turns[3 * turn];
    }

    /**
     * The way on from the mouth, over the open ground.
     *
     * @param outside       The path from the mouth to the other end.
     * @param outsideMetres How far that is, in metres.
     * @param towards       Which way that is from the mouth: a vector, in metres.
     * @return This way, going on from its mouth.
     */
    Corridor leaving(LinkPath outside, double outsideMetres, double[] towards) {
        var direction = lastDirection;
        var turn = 0.0;
        if (direction != null) {
            var norm = Math.sqrt(towards[0] * towards[0] + towards[1] * towards[1] + towards[2] * towards[2]);
            if (norm > 0) {
                var cos = (direction[0] * towards[0] + direction[1] * towards[1] + direction[2] * towards[2]) / norm;
                turn = Math.acos(Math.clamp(cos, -1, 1));
            }
        }
        return new Corridor(
            metres, materials, guide, turns, walls, mouth, lastLeg, mouthWidth, lastDirection, outside, Math.max(outsideMetres, 1), turn
        ).along(path);
    }

    /**
     * Whether this way needs a path on from its mouth, which it hasn't got.
     *
     * @return Whether it's waiting for one.
     */
    boolean isUnfinished() {
        return mouth != null && outside == null;
    }

    /**
     * The way's loss at a frequency.
     *
     * @param frequencyMHz The frequency, in MHz.
     * @return The loss, in dB, or infinity if the way is unfinished.
     */
    double loss(double frequencyMHz) {
        if (isUnfinished()) return Double.POSITIVE_INFINITY;
        var wavelength = RadioMath.wavelength(frequencyMHz);
        var loss = LinkPath.loss(RadioMaterial.attenuationTable(frequencyMHz), materials) + guide.loss(frequencyMHz);
        for (var i = 0; i < turns.length / 3; i++) {
            loss += turnLoss(walls[i], turns[3 * i], turns[3 * i + 1], turns[3 * i + 2], frequencyMHz);
        }

        var outside = this.outside;
        if (outside == null) return loss + RadioMath.freeSpaceLoss(metres, frequencyMHz);

        // Out of the mouth, towards the other end: diffraction round its rim, if the other end isn't in front of it.
        var halfAngle = Math.atan2(mouthWidth / 2, Math.max(lastLeg, 1));
        var bend = (mouthTurn - halfAngle) * Math.sqrt(2 * lastLeg * outsideMetres / (wavelength * (lastLeg + outsideMetres)));
        return loss + outside.evaluate(frequencyMHz).loss() + 20 * Math.log10((metres + outsideMetres) / outsideMetres)
            + RadioMath.knifeEdgeLoss(bend);
    }

    /**
     * What a turn along a tunnel costs: the better of glancing off the outer wall and diffracting round the inner
     * corner, their powers added.
     *
     * @param wall         What the outer wall is made of.
     * @param angle        The angle it turns through, in radians.
     * @param before       How long the leg before it is, in metres.
     * @param after        How long the leg after it is, in metres.
     * @param frequencyMHz The frequency, in MHz.
     * @return The loss, in dB.
     */
    static double turnLoss(RadioMaterial wall, double angle, double before, double after, double frequencyMHz) {
        if (angle <= 0) return 0;
        var glancing = wall.reflectionLoss(frequencyMHz, Math.sin(angle / 2))
            + Math.max(0, Math.toDegrees(angle - GENTLE_TURN)) * SHARP_TURN_LOSS;
        var wavelength = RadioMath.wavelength(frequencyMHz);
        var diffracted = RadioMath.knifeEdgeLoss(angle * Math.sqrt(2 * before * after / (wavelength * (before + after))));
        return -10 * Math.log10(Math.pow(10, -glancing / 10) + Math.pow(10, -diffracted / 10));
    }
}
