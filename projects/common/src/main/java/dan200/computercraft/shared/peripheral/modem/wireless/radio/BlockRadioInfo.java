// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

/**
 * The radio properties of a block.
 *
 * @param material The material the block is made of.
 * @param fill     How much of the block is filled by the material, between 0 and 1. A fence is mostly air, a slab is
 *                 half full.
 * @param built    Whether the block is one people build with (planks, bricks, cobblestone, glass), rather than natural
 *                 terrain. A wall one block thick stands for a much thinner wall, so built blocks lose less (see
 *                 {@link RadioEnvironment#builtLossScale()}).
 */
public record BlockRadioInfo(RadioMaterial material, float fill, boolean built) {
    public static final BlockRadioInfo AIR = new BlockRadioInfo(RadioMaterial.AIR, 0, false);

    /** How much of a block with no collision (a plant, a torch) is filled: they're mostly air. */
    public static final float NON_SOLID_FILL = 0.1f;

    /**
     * Plants with no collision (grass, flowers, crops, sugar cane), as the model takes what's between the canopy and the
     * surface where only heights are known (see {@link TerrainView#canopyHeight}): mostly air, as they are loaded.
     */
    public static final BlockRadioInfo PLANTS = new BlockRadioInfo(RadioMaterial.VEGETATION, NON_SOLID_FILL, false);

    /**
     * Leaves by depth below a canopy's top, where only heights are known (see {@link #crown}): measured in the forests
     * of a Tellus server (vanilla trees), whose canopy columns are all leaves in their top block, 91% in the next, then
     * 51%, 37%, and about 20% from four down, the rest being air between the trunks (and a little wood).
     */
    private static final BlockRadioInfo[] CROWN = {
        new BlockRadioInfo(RadioMaterial.VEGETATION, 1), new BlockRadioInfo(RadioMaterial.VEGETATION, 0.9f),
        new BlockRadioInfo(RadioMaterial.VEGETATION, 0.5f), new BlockRadioInfo(RadioMaterial.VEGETATION, 0.35f),
        new BlockRadioInfo(RadioMaterial.VEGETATION, 0.2f),
    };

    /**
     * A block of canopy, as the model takes one where only heights are known (between the ground and the canopy, see
     * {@link TerrainView#canopyHeight}): a tree's crown is leaves at the top and mostly air beneath, so the deeper below
     * the canopy's top, the less full of leaves. A ray grazing a forest a few blocks up passes mostly between trunks.
     *
     * @param depth How far below the canopy's top block the block is: 0 for that block.
     * @return The block's properties.
     */
    public static BlockRadioInfo crown(int depth) {
        return CROWN[Math.clamp(depth, 0, CROWN.length - 1)];
    }

    public BlockRadioInfo {
        if (fill < 0 || fill > 1) throw new IllegalArgumentException("fill must be between 0 and 1");
    }

    /**
     * A block of natural terrain.
     *
     * @param material The material the block is made of.
     * @param fill     How much of the block is filled by the material, between 0 and 1.
     */
    public BlockRadioInfo(RadioMaterial material, float fill) {
        this(material, fill, false);
    }

    /**
     * A full block of natural terrain.
     *
     * @param material The material the block is made of.
     * @return The block's properties.
     */
    public static BlockRadioInfo full(RadioMaterial material) {
        return new BlockRadioInfo(material, 1, false);
    }

    /**
     * A full block people build with.
     *
     * @param material The material the block is made of.
     * @return The block's properties.
     */
    public static BlockRadioInfo built(RadioMaterial material) {
        return new BlockRadioInfo(material, 1, true);
    }

    /**
     * Whether a signal can reflect off this block's face: it's at least half full of something solid.
     *
     * @return Whether it can.
     */
    public boolean reflects() {
        return fill >= 0.5f && material.reflects();
    }
}
