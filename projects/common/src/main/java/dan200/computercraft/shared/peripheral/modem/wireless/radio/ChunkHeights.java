// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import net.minecraft.util.Mth;
import net.minecraft.util.SimpleBitStorage;
import net.minecraft.world.level.chunk.ChunkAccess;
import net.minecraft.world.level.levelgen.Heightmap;
import org.jspecify.annotations.Nullable;

/**
 * A snapshot of the ground, canopy and surface heights of a chunk. This is all the propagation model needs to know about
 * chunks which aren't loaded, and at 1KiB per chunk (and a quarter as much again for one with plants) is cheap enough
 * to keep around for a large area.
 *
 * @see TerrainView#groundHeight(int, int)
 * @see TerrainView#canopyHeight(int, int)
 * @see TerrainView#surfaceHeight(int, int)
 */
public final class ChunkHeights {
    private final short @Nullable [] ground;
    private final short @Nullable [] surface;
    private final byte @Nullable [] plants;
    private final Source source;
    private final long created;
    private final int top;

    /**
     * Create a new snapshot, taking everything above the ground to be leaves.
     *
     * @param ground  The first free Y position above the ground in each column, or {@code null} if this chunk's heights
     *                could not be found. Indexed by {@code x + z * 16}.
     * @param surface The first free Y position above everything in each column.
     * @param source  Where these heights came from.
     * @param created When this snapshot was taken, in milliseconds.
     */
    public ChunkHeights(short @Nullable [] ground, short @Nullable [] surface, Source source, long created) {
        this(ground, surface, null, source, created);
    }

    /**
     * Create a new snapshot.
     *
     * @param ground  The first free Y position above the ground in each column, or {@code null} if this chunk's heights
     *                could not be found. Indexed by {@code x + z * 16}.
     * @param surface The first free Y position above everything in each column.
     * @param plants  How many blocks at the top of each column are plants with no collision rather than leaves: the
     *                surface less the canopy, at most 255 (see {@link #plants}). {@code null} if none are.
     * @param source  Where these heights came from.
     * @param created When this snapshot was taken, in milliseconds.
     */
    public ChunkHeights(short @Nullable [] ground, short @Nullable [] surface, byte @Nullable [] plants, Source source, long created) {
        this.ground = ground;
        this.surface = surface;
        this.plants = plants;
        this.source = source;
        this.created = created;
        top = top(ground, surface);
    }

    /**
     * How many blocks at the top of each column are plants rather than leaves: the surface less the canopy, the canopy
     * being no lower than the ground.
     *
     * @param ground  The ground heights.
     * @param canopy  The canopy heights.
     * @param surface The surface heights.
     * @return The depth of each column's plants, or {@code null} if no column has any.
     */
    static byte @Nullable [] plants(short[] ground, short[] canopy, short[] surface) {
        byte[] plants = null;
        for (var i = 0; i < 256; i++) {
            var depth = surface[i] - Math.clamp(canopy[i], ground[i], surface[i]);
            if (depth <= 0) continue;
            if (plants == null) plants = new byte[256];
            plants[i] = (byte) Math.min(depth, 255);
        }
        return plants;
    }

    private static int top(short @Nullable [] ground, short @Nullable [] surface) {
        if (ground == null || surface == null) return TerrainView.UNKNOWN;
        int top = Short.MIN_VALUE;
        for (var height : ground) top = Math.max(top, height);
        for (var height : surface) top = Math.max(top, height);
        return top;
    }

    /**
     * The top of the chunk: the highest of its columns' ground and surface heights (see {@link TerrainView#chunkTop}).
     *
     * @return The top, or {@link TerrainView#UNKNOWN} if the heights aren't known.
     */
    public int top() {
        return top;
    }

    public Source source() {
        return source;
    }

    public long created() {
        return created;
    }

    public enum Source {
        /** Taken from a loaded chunk, usually as it was unloaded. */
        CHUNK,
        /** Read from the chunk's heightmaps on disk. */
        DISK,
        /** Read from Distant Horizons' LOD data. */
        DISTANT_HORIZONS,
        /** Estimated by the chunk generator. This only knows about terrain, not trees or buildings. */
        GENERATOR,
        /** We don't know anything about this chunk. */
        UNAVAILABLE,
    }

    public static ChunkHeights unavailable() {
        return new ChunkHeights(null, null, Source.UNAVAILABLE, System.currentTimeMillis());
    }

    public boolean isAvailable() {
        return ground != null;
    }

    public int ground(int x, int z) {
        var ground = this.ground;
        return ground == null ? TerrainView.UNKNOWN : ground[(x & 15) + (z & 15) * 16];
    }

    public int surface(int x, int z) {
        var surface = this.surface;
        return surface == null ? TerrainView.UNKNOWN : surface[(x & 15) + (z & 15) * 16];
    }

    public int canopy(int x, int z) {
        var surface = this.surface;
        if (surface == null) return TerrainView.UNKNOWN;
        var i = (x & 15) + (z & 15) * 16;
        var plants = this.plants;
        return plants == null ? surface[i] : surface[i] - (plants[i] & 0xFF);
    }

    /**
     * Take a snapshot of a chunk's heightmaps.
     *
     * @param chunk The chunk to snapshot.
     * @return The chunk's heights.
     */
    public static ChunkHeights of(ChunkAccess chunk) {
        var ground = new short[256];
        var canopy = new short[256];
        var surface = new short[256];
        for (var z = 0; z < 16; z++) {
            for (var x = 0; x < 16; x++) {
                var groundY = chunk.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x, z) + 1;
                ground[x + z * 16] = (short) groundY;
                canopy[x + z * 16] = (short) (chunk.getHeight(Heightmap.Types.MOTION_BLOCKING, x, z) + 1);
                surface[x + z * 16] = (short) Math.max(groundY, chunk.getHeight(Heightmap.Types.WORLD_SURFACE, x, z) + 1);
            }
        }
        return new ChunkHeights(ground, surface, plants(ground, canopy, surface), Source.CHUNK, System.currentTimeMillis());
    }

    /**
     * Decode a pair of heightmaps, as stored in a chunk's NBT, taking everything above the ground to be leaves.
     *
     * @param groundData  The {@code MOTION_BLOCKING_NO_LEAVES} heightmap.
     * @param surfaceData The {@code WORLD_SURFACE} heightmap.
     * @param minY        The level's minimum Y position.
     * @param height      The level's height.
     * @return The decoded heights, or {@code null} if the data was not in the format we expected (for instance, it came
     * from an older version or the world height has changed).
     */
    public static @Nullable ChunkHeights decode(long[] groundData, long[] surfaceData, int minY, int height) {
        return decode(groundData, null, surfaceData, minY, height);
    }

    /**
     * Decode a chunk's heightmaps, as stored in its NBT.
     *
     * @param groundData  The {@code MOTION_BLOCKING_NO_LEAVES} heightmap.
     * @param canopyData  The {@code MOTION_BLOCKING} heightmap, or {@code null} to take everything above the ground to
     *                    be leaves.
     * @param surfaceData The {@code WORLD_SURFACE} heightmap.
     * @param minY        The level's minimum Y position.
     * @param height      The level's height.
     * @return The decoded heights, or {@code null} if the data was not in the format we expected (for instance, it came
     * from an older version or the world height has changed).
     */
    public static @Nullable ChunkHeights decode(
        long[] groundData, long @Nullable [] canopyData, long[] surfaceData, int minY, int height
    ) {
        var bits = Mth.ceillog2(height + 1);
        SimpleBitStorage groundStorage, surfaceStorage;
        SimpleBitStorage canopyStorage = null;
        try {
            groundStorage = new SimpleBitStorage(bits, 256, groundData);
            surfaceStorage = new SimpleBitStorage(bits, 256, surfaceData);
            if (canopyData != null) canopyStorage = new SimpleBitStorage(bits, 256, canopyData);
        } catch (RuntimeException e) {
            return null;
        }

        var ground = new short[256];
        var surface = new short[256];
        for (var i = 0; i < 256; i++) {
            ground[i] = (short) (groundStorage.get(i) + minY);
            surface[i] = (short) Math.max(ground[i], surfaceStorage.get(i) + minY);
        }
        byte[] plants = null;
        if (canopyStorage != null) {
            var canopy = new short[256];
            for (var i = 0; i < 256; i++) canopy[i] = (short) (canopyStorage.get(i) + minY);
            plants = plants(ground, canopy, surface);
        }
        return new ChunkHeights(ground, surface, plants, Source.DISK, System.currentTimeMillis());
    }
}
