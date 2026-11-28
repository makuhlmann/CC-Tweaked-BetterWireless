// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.jspecify.annotations.Nullable;

/**
 * The world, as seen by the propagation model.
 * <p>
 * Implementations must never load chunks. Instead, they should return {@link #UNKNOWN} or {@code null} for anything
 * they don't know about, and the model will make a best guess.
 */
public interface TerrainView {
    int UNKNOWN = Integer.MIN_VALUE;

    /**
     * What {@link #chunkTop} says of a chunk none of whose columns' heights are known, so the model goes by its profile
     * there.
     */
    int NO_HEIGHTS = Integer.MIN_VALUE + 1;

    /**
     * The height of the ground in a column: the first free Y position above every motion-blocking block other than
     * leaves. This is the {@code MOTION_BLOCKING_NO_LEAVES} heightmap, so includes fluids and buildings.
     *
     * @param x The block X coordinate.
     * @param z The block Z coordinate.
     * @return The ground height, or {@link #UNKNOWN}.
     */
    int groundHeight(int x, int z);

    /**
     * The height of the surface in a column: the first free Y position above every non-air block, including leaves.
     * This is the {@code WORLD_SURFACE} heightmap.
     *
     * @param x The block X coordinate.
     * @param z The block Z coordinate.
     * @return The surface height, or {@link #UNKNOWN}.
     */
    int surfaceHeight(int x, int z);

    /**
     * The height of the canopy in a column: the first free Y position above every block which stops movement, leaves
     * included. This is the {@code MOTION_BLOCKING} heightmap. Where only heights are known, the model takes what's
     * between the {@linkplain #groundHeight ground} and the canopy to be leaves, and what's between the canopy and the
     * {@linkplain #surfaceHeight surface} to be plants with no collision (grass, flowers, crops, sugar cane), which are
     * mostly air, as such blocks are when they're loaded.
     * <p>
     * By default this is the surface: everything above the ground is taken to be leaves.
     *
     * @param x The block X coordinate.
     * @param z The block Z coordinate.
     * @return The canopy height, or {@link #UNKNOWN}.
     */
    default int canopyHeight(int x, int z) {
        return surfaceHeight(x, z);
    }

    /**
     * Get the radio properties of a block.
     *
     * @param x The block X coordinate.
     * @param y The block Y coordinate.
     * @param z The block Z coordinate.
     * @return The block's properties, or {@code null} if the block is not loaded.
     */
    @Nullable
    BlockRadioInfo block(int x, int y, int z);

    /**
     * The top of a chunk which isn't loaded: the first Y position above every block in it, the highest of its columns'
     * {@linkplain #surfaceHeight surface} and {@linkplain #groundHeight ground} heights. Above this the model takes
     * the chunk to be nothing but air, so a walk along a ray above it needn't look at each block: that's most of a long
     * link, which crosses thousands of chunks high above the ground. Where any column reaches the ray (a mountain, a
     * tree, a building), the blocks there are walked as usual.
     * <p>
     * A chunk none of whose columns' heights are known is {@link #NO_HEIGHTS}: the model goes by its profile there,
     * which it can tell the same way. A loaded chunk, whose blocks are read rather than guessed, should be
     * {@link #UNKNOWN}, as should one with only some heights known.
     *
     * @param chunkX The chunk's X coordinate.
     * @param chunkZ The chunk's Z coordinate.
     * @return The top, {@link #NO_HEIGHTS}, or {@link #UNKNOWN}, in which case each block is looked at.
     */
    default int chunkTop(int chunkX, int chunkZ) {
        return UNKNOWN;
    }

    /**
     * The height of this world's ceiling, if it has one, as the Nether does: the first Y position above it.
     * <p>
     * The heights of such a world are those of its ceiling, and say nothing of the space beneath it: every column looks
     * like solid rock. So where blocks aren't loaded, the model takes that space to be mostly open, rather than going
     * by the heights. Above the ceiling is open ground, as anywhere else.
     *
     * @return The ceiling's height, or {@link #UNKNOWN} if the world is open to the sky.
     */
    default int ceilingHeight() {
        return UNKNOWN;
    }
}
