// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.jspecify.annotations.Nullable;

import java.util.List;

/**
 * What lies along a link between two antennas, whatever the frequency: how far apart and how high they are, how much
 * of each material the signal passes through, the obstacles it diffracts over, and the walls near either end it may
 * reflect off.
 * <p>
 * Finding these means walking the blocks along the link and sampling the terrain, which is the expensive part of
 * evaluating it. Turning them into a loss at a particular frequency ({@link #evaluate(double)}) is cheap, so a link is
 * traced once ({@link PropagationModel#trace}) and then evaluated for each frequency it's used at: the two directions
 * of a link whose uplink and downlink use different frequencies, say.
 * <p>
 * The walks along the link stop once the signal is lost at every frequency for the budget it was traced for
 * ({@link #budget()}). So the path's losses are exact for any link within that budget, and only lower bounds (which
 * are still more than the budget) for those beyond it. A link within the budget at some frequency is exact at that
 * frequency for any budget, so the path serves stronger transmitters too ({@link #serves(double, double)}).
 */
public final class LinkPath {
    private final double distance;
    private final boolean groundReflection;
    private final double height1;
    private final double height2;
    private final double budget;
    private final boolean walked;
    private final double[] through;
    private final double @Nullable [] txEscape;
    private final double @Nullable [] rxEscape;
    private final RadioMath.@Nullable DiffractionEdge diffraction;
    private final List<Reflection> reflections;
    private final @Nullable TunnelGuide guide;
    private final @Nullable Corridor corridor;

    /**
     * Create a path.
     *
     * @param distance         The distance between the antennas, in metres.
     * @param groundReflection Whether to use the two-ray ground reflection model.
     * @param height1          The height of the first antenna above the average terrain, in metres.
     * @param height2          The height of the second antenna above the average terrain, in metres.
     * @param budget           The largest link budget the path was traced for, in dB.
     * @param walked           Whether the blocks along the path were walked. They aren't when distance alone loses more
     *                         than the budget.
     * @param through          How many metres of each material the straight path passes through, scaled by how full
     *                         each block is and by the material loss multiplier, indexed by
     *                         {@link RadioMaterial#ordinal()}.
     * @param txEscape         The same, for the signal leaving any enclosure around the first antenna, or
     *                         {@code null} if it doesn't.
     * @param rxEscape         The same for the second antenna.
     * @param diffraction      The obstacles the signal diffracts over once it has left both enclosures, if any.
     * @param reflections      The paths reflected off walls near either end.
     * @param guide            The tunnel the straight path runs along, if any.
     * @param corridor         A way along tunnels from a radio underground whose straight way is blocked, if any.
     */
    LinkPath(
        double distance, boolean groundReflection, double height1, double height2, double budget, boolean walked,
        double[] through, double @Nullable [] txEscape, double @Nullable [] rxEscape, RadioMath.@Nullable DiffractionEdge diffraction,
        List<Reflection> reflections, @Nullable TunnelGuide guide, @Nullable Corridor corridor
    ) {
        this.distance = distance;
        this.groundReflection = groundReflection;
        this.height1 = height1;
        this.height2 = height2;
        this.budget = budget;
        this.walked = walked;
        this.through = through;
        this.txEscape = txEscape;
        this.rxEscape = rxEscape;
        this.diffraction = diffraction;
        this.reflections = reflections;
        this.guide = guide == null || guide.isEmpty() ? null : guide;
        this.corridor = corridor;
    }

    /**
     * The way along tunnels from a radio underground, if there is one.
     *
     * @return The way.
     */
    @Nullable
    Corridor corridor() {
        return corridor;
    }

    /**
     * The link budget this path was traced for.
     *
     * @return The budget, in dB.
     */
    public double budget() {
        return budget;
    }

    /**
     * Whether this path's loss at a frequency is right for a link with some budget. It is if the budget is no more
     * than the path was traced for, or if the link is within the budget it was traced for at that frequency, as then
     * walking further would change nothing.
     *
     * @param frequencyMHz The frequency, in MHz.
     * @param budget       The link's budget, in dB.
     * @return Whether the path serves the link.
     */
    public boolean serves(double frequencyMHz, double budget) {
        return budget <= this.budget || evaluate(frequencyMHz).loss() <= this.budget;
    }

    /**
     * Whether the blocks along the link were walked. They aren't when distance alone loses more than the budget at
     * every frequency.
     *
     * @return Whether they were walked.
     */
    boolean walked() {
        return walked;
    }

    /**
     * Evaluate the link at a frequency.
     *
     * @param frequencyMHz The frequency, in MHz.
     * @return The evaluated link. If its loss is more than {@link #budget()}, the individual components are lower bounds.
     */
    public LinkResult evaluate(double frequencyMHz) {
        // Along a tunnel, the signal is guided: distance costs what it does in free space, and the tunnel's walls more.
        var guide = this.guide;
        var groundReflection = this.groundReflection && (guide == null || !guide.guides(distance));
        var base = baseLoss(distance, groundReflection, height1, height2, frequencyMHz);
        var none = Double.POSITIVE_INFINITY;
        if (!walked) return new LinkResult(base, base, 0, 0, 0, none, none);

        var attenuation = RadioMaterial.attenuationTable(frequencyMHz);
        var through = throughLoss(attenuation, this.through, frequencyMHz) + (guide == null ? 0 : guide.loss(frequencyMHz));
        var over = Double.POSITIVE_INFINITY;
        var diffraction = 0.0;
        if (txEscape != null && rxEscape != null) {
            diffraction = this.diffraction == null ? 0 : this.diffraction.loss(RadioMath.wavelength(frequencyMHz));
            over = loss(attenuation, txEscape) + loss(attenuation, rxEscape) + diffraction;
        }

        var direct = base + Math.min(through, over);
        var corridor = this.corridor == null ? none : this.corridor.loss(frequencyMHz);
        if (reflections.isEmpty() && corridor == none) return new LinkResult(direct, base, through, over, diffraction, none, none);

        // Each reflected path, and a way along tunnels, brings some of the signal by another way, which adds to what
        // comes directly.
        var reflectedPower = 0.0;
        for (var reflection : reflections) {
            var extra = reflection.loss(frequencyMHz, attenuation);
            if (extra == Double.POSITIVE_INFINITY) continue;
            var loss = baseLoss(reflection.length(), groundReflection, height1, height2, frequencyMHz) + extra;
            reflectedPower += Math.pow(10, -loss / 10);
        }
        var corridorPower = corridor == none ? 0 : Math.pow(10, -corridor / 10);
        if (reflectedPower <= 0 && corridorPower <= 0) return new LinkResult(direct, base, through, over, diffraction, none, none);
        var reflected = reflectedPower <= 0 ? none : -10 * Math.log10(reflectedPower);
        var total = -10 * Math.log10(Math.pow(10, -direct / 10) + reflectedPower + corridorPower);
        return new LinkResult(total, base, through, over, diffraction, reflected, corridor);
    }

    /**
     * The paths reflected off walls near either end.
     *
     * @return The reflections.
     */
    List<Reflection> reflections() {
        return reflections;
    }

    /**
     * The loss from distance alone.
     *
     * @param distance         The distance between the antennas, in metres.
     * @param groundReflection Whether to use the two-ray ground reflection model.
     * @param height1          The height of the first antenna above the average terrain, in metres.
     * @param height2          The height of the second antenna above the average terrain, in metres.
     * @param frequencyMHz     The frequency, in MHz.
     * @return The loss, in dB. This never decreases as the frequency rises.
     */
    static double baseLoss(double distance, boolean groundReflection, double height1, double height2, double frequencyMHz) {
        return groundReflection
            ? RadioMath.groundReflectionLoss(distance, frequencyMHz, height1, height2)
            : RadioMath.freeSpaceLoss(distance, frequencyMHz);
    }

    /**
     * The loss straight through some materials: as {@link #loss}, but with the leaves' share limited as
     * {@link #vegetationLoss} has it.
     *
     * @param attenuation  Each material's attenuation, in dB per metre.
     * @param metres       How many metres of each material there are.
     * @param frequencyMHz The frequency, in MHz.
     * @return The loss, in dB.
     */
    static double throughLoss(double[] attenuation, double[] metres, double frequencyMHz) {
        var vegetation = RadioMaterial.VEGETATION.ordinal();
        var leaves = attenuation[vegetation] * metres[vegetation];
        return loss(attenuation, metres) - leaves + vegetationLoss(leaves, frequencyMHz);
    }

    /**
     * What leaves cost a path, from what they would at their specific attenuation: the excess attenuation for a
     * terminal within woodland of ITU-R P.833-10 (section 2.1, equation 1), {@code A_m (1 - exp(-loss / A_m))}. A short
     * stretch of leaves costs what its attenuation says; a long one at most {@link #maxVegetationLoss}, since by then
     * what reaches the far side comes over the top of the vegetation and scattered within it, not straight through.
     *
     * @param loss         The leaves' loss at their specific attenuation, in dB.
     * @param frequencyMHz The frequency, in MHz.
     * @return Their loss, in dB.
     */
    static double vegetationLoss(double loss, double frequencyMHz) {
        if (loss <= 0) return 0;
        var most = maxVegetationLoss(frequencyMHz);
        return most * (1 - Math.exp(-loss / most));
    }

    /**
     * The most leaves can cost a path: ITU-R P.833-10's {@code A_m = A_1 f^α} (section 2.1, equation 2), with
     * {@code A_1 = 1.37} dB and {@code α = 0.42} as measured in mixed forest near St. Petersburg between 105.9 and
     * 2117.5 MHz, with the receiver 1.5 m up (as a player holds a pocket computer): about 18 dB at 465 MHz, 24 dB at
     * 930 MHz and 34 dB at 2.1 GHz.
     *
     * @param frequencyMHz The frequency, in MHz.
     * @return The loss, in dB.
     */
    static double maxVegetationLoss(double frequencyMHz) {
        return 1.37 * Math.pow(frequencyMHz, 0.42);
    }

    /**
     * The loss through some materials.
     *
     * @param attenuation Each material's attenuation, in dB per metre.
     * @param metres      How many metres of each material there are.
     * @return The loss, in dB.
     */
    static double loss(double[] attenuation, double[] metres) {
        var loss = 0.0;
        for (var i = 0; i < metres.length; i++) {
            if (metres[i] != 0) loss += attenuation[i] * metres[i];
        }
        return loss;
    }
}
