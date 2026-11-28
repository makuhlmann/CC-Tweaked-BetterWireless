// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import net.minecraft.util.Mth;
import net.minecraft.util.SimpleBitStorage;
import org.junit.jupiter.api.Test;

import java.util.Arrays;

import static org.junit.jupiter.api.Assertions.*;

public class ChunkHeightsTest {
    private static final int MIN_Y = -64, HEIGHT = 384;

    @Test
    public void plantsAreBetweenTheCanopyAndTheSurface() {
        var ground = fill(64);
        var canopy = fill(64);
        var surface = fill(66); // Tall grass everywhere.
        canopy[1] = surface[1] = 70; // A tree's leaves.
        canopy[2] = 70; // Leaves with something which doesn't stop movement on top.
        surface[2] = 71;

        var heights = new ChunkHeights(ground, surface, ChunkHeights.plants(ground, canopy, surface), ChunkHeights.Source.DISK, 0);
        assertEquals(64, heights.ground(0, 0));
        assertEquals(64, heights.canopy(0, 0), "Grass is plants");
        assertEquals(66, heights.surface(0, 0));
        assertEquals(70, heights.canopy(1, 0), "Leaves are canopy");
        assertEquals(70, heights.canopy(2, 0));
        assertEquals(71, heights.surface(2, 0));
    }

    @Test
    public void withoutPlantsTheCanopyIsTheSurface() {
        var ground = fill(64);
        var surface = fill(70);
        assertNull(ChunkHeights.plants(ground, surface, surface), "No plants takes no room");
        // A canopy below the ground (as MOTION_BLOCKING can't be, but a source might say) is the ground.
        assertNull(ChunkHeights.plants(ground, fill(60), ground));

        var heights = new ChunkHeights(ground, surface, ChunkHeights.Source.DISK, 0);
        assertEquals(70, heights.canopy(5, 5), "Everything above the ground is leaves");
        assertEquals(TerrainView.UNKNOWN, ChunkHeights.unavailable().canopy(0, 0));
    }

    @Test
    public void decodesTheCanopyFromItsHeightmap() {
        var ground = fill(64);
        var canopy = fill(64);
        var surface = fill(65);
        canopy[17] = surface[17] = 72;

        var heights = ChunkHeights.decode(encode(ground), encode(canopy), encode(surface), MIN_Y, HEIGHT);
        assertNotNull(heights);
        assertEquals(64, heights.canopy(0, 0));
        assertEquals(65, heights.surface(0, 0));
        assertEquals(72, heights.canopy(1, 1));

        var leaves = ChunkHeights.decode(encode(ground), encode(surface), MIN_Y, HEIGHT);
        assertNotNull(leaves);
        assertEquals(65, leaves.canopy(0, 0), "Without the canopy's heightmap, all is leaves");
    }

    private static short[] fill(int height) {
        var heights = new short[256];
        Arrays.fill(heights, (short) height);
        return heights;
    }

    // As a chunk's NBT has them: the height of the first free block, less the level's minimum.
    private static long[] encode(short[] heights) {
        var storage = new SimpleBitStorage(Mth.ceillog2(HEIGHT + 1), 256);
        for (var i = 0; i < 256; i++) storage.set(i, heights[i] - MIN_Y);
        return storage.getRaw();
    }
}
