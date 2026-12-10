// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import net.minecraft.util.Mth;
import net.minecraft.util.SimpleBitStorage;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.PalettedContainer;
import org.jspecify.annotations.Nullable;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.function.Function;

/**
 * What the blocks of one 16×16×16 section of a chunk are made of, as the propagation model sees them: a snapshot, kept
 * for chunks which aren't loaded (see {@link LevelSections}).
 * <p>
 * Blocks are kept as their {@link BlockRadioInfo}, not their state, so all the ores, gravel and stone of a section
 * underground are one entry. Most such sections then need a bit a block or none at all (half a KiB, or nothing), against
 * the four bits or more a section's block states take.
 */
final class SectionBlocks {
    /** A section with nothing in it, as chunks don't save their empty sections. */
    static final SectionBlocks AIR = new SectionBlocks(new BlockRadioInfo[]{ BlockRadioInfo.AIR }, null);

    private final BlockRadioInfo[] palette;
    private final @Nullable SimpleBitStorage storage;

    private SectionBlocks(BlockRadioInfo[] palette, @Nullable SimpleBitStorage storage) {
        this.palette = palette;
        this.storage = storage;
    }

    /**
     * Get the properties of a block.
     *
     * @param x The block's X position. Only the position within the section matters.
     * @param y The block's Y position.
     * @param z The block's Z position.
     * @return The block's properties.
     */
    BlockRadioInfo get(int x, int y, int z) {
        var storage = this.storage;
        return storage == null ? palette[0] : palette[storage.get(index(x, y, z))];
    }

    /**
     * Whether every block of the section is the same.
     *
     * @return Whether it's uniform.
     */
    boolean isUniform() {
        return storage == null;
    }

    /**
     * Roughly how much memory the snapshot holds.
     *
     * @return The size, in bytes.
     */
    int bytes() {
        var storage = this.storage;
        return 32 + 8 * palette.length + (storage == null ? 0 : 8 * storage.getRaw().length);
    }

    // The order of PalettedContainer's section strategy.
    private static int index(int x, int y, int z) {
        return ((y & 15) << 8) | ((z & 15) << 4) | (x & 15);
    }

    /**
     * Take a snapshot of a section's blocks.
     *
     * @param states The section's block states.
     * @return The snapshot.
     */
    static SectionBlocks of(PalettedContainer<BlockState> states) {
        return of(states, BlockRadioProperties::get);
    }

    /**
     * Take a snapshot of a section's blocks.
     *
     * @param states  The section's block states.
     * @param mapping What each state is, to radio.
     * @return The snapshot.
     */
    static SectionBlocks of(PalettedContainer<BlockState> states, Function<BlockState, BlockRadioInfo> mapping) {
        // Most sections underground are one material throughout, even with ores in them: then there's nothing to store.
        var distinct = new ArrayList<BlockRadioInfo>(2);
        var byState = new IdentityHashMap<BlockState, BlockRadioInfo>();
        states.forEachInPalette(state -> {
            var info = mapping.apply(state);
            byState.put(state, info);
            if (!distinct.contains(info)) distinct.add(info);
        });
        if (distinct.size() == 1) return uniform(distinct.get(0));

        var blocks = new BlockRadioInfo[16 * 16 * 16];
        BlockState last = null;
        BlockRadioInfo lastInfo = BlockRadioInfo.AIR;
        for (var y = 0; y < 16; y++) {
            for (var z = 0; z < 16; z++) {
                for (var x = 0; x < 16; x++) {
                    var state = states.get(x, y, z);
                    if (state != last) {
                        last = state;
                        var info = byState.get(state);
                        lastInfo = info == null ? mapping.apply(state) : info;
                    }
                    blocks[index(x, y, z)] = lastInfo;
                }
            }
        }
        return of(blocks);
    }

    /**
     * Take a snapshot of a section's blocks.
     *
     * @param blocks Each block's properties, indexed by {@code y << 8 | z << 4 | x}.
     * @return The snapshot.
     */
    static SectionBlocks of(BlockRadioInfo[] blocks) {
        if (blocks.length != 16 * 16 * 16) throw new IllegalArgumentException("A section has 4096 blocks");
        var palette = new ArrayList<BlockRadioInfo>(4);
        var ids = new HashMap<BlockRadioInfo, Integer>();
        var indices = new int[blocks.length];
        BlockRadioInfo last = null;
        var lastId = -1;
        for (var i = 0; i < blocks.length; i++) {
            var info = blocks[i];
            if (info != last) {
                last = info;
                lastId = ids.computeIfAbsent(info, k -> {
                    palette.add(k);
                    return palette.size() - 1;
                });
            }
            indices[i] = lastId;
        }

        // A section's palette may name states no block uses any more.
        if (palette.size() == 1) return uniform(palette.get(0));
        var bits = Math.max(1, Mth.ceillog2(palette.size()));
        return new SectionBlocks(palette.toArray(new BlockRadioInfo[0]), new SimpleBitStorage(bits, indices.length, indices));
    }

    /**
     * A section which is all one thing.
     *
     * @param info What it is.
     * @return The snapshot.
     */
    static SectionBlocks uniform(BlockRadioInfo info) {
        return info.equals(BlockRadioInfo.AIR) ? AIR : new SectionBlocks(new BlockRadioInfo[]{ info }, null);
    }
}
