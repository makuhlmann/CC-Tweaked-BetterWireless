// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import it.unimi.dsi.fastutil.longs.LongSet;
import it.unimi.dsi.fastutil.longs.LongSets;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.levelgen.Heightmap;
import org.jspecify.annotations.Nullable;

import java.util.function.LongPredicate;

/**
 * A {@link TerrainView} of a real level. Loaded chunks are read directly, and everything else comes from the
 * {@link LevelHeights} cache, and for a link from below the ground, the {@link LevelSections} cache.
 * <p>
 * This must only be used from the server thread, as it reads chunks directly.
 */
final class LevelTerrainView implements TerrainView, MissingSections.Lookup {
    private final ServerLevel level;
    private final LevelHeights heights;
    private final @Nullable LevelSections sections;
    private final int minY, maxY;
    private final int ceiling;

    private long lastPos = Long.MAX_VALUE;
    private @Nullable LevelChunk lastChunk;
    private @Nullable ChunkHeights lastHeights;

    /** The sections of unloaded chunks the trace may read (see {@link MissingSections#allowed()}). */
    private LongSet allowedSections = LongSets.EMPTY_SET;
    private boolean sectionsLooked;
    private LevelSections.@Nullable ChunkSections lastSections;
    private boolean missedSection;
    private LongPredicate heightRequester = chunk -> false;

    LevelTerrainView(ServerLevel level, LevelHeights heights, @Nullable LevelSections sections) {
        this.level = level;
        this.heights = heights;
        this.sections = sections;
        minY = level.getMinY();
        maxY = level.getMaxY();
        // The Nether is 256 blocks tall, with its ceiling halfway up, at its logical height.
        var type = level.dimensionType();
        ceiling = type.hasCeiling() ? type.minY() + type.logicalHeight() : UNKNOWN;
    }

    @Override
    public int ceilingHeight() {
        return ceiling;
    }

    private void select(int x, int z) {
        var pos = ChunkPos.pack(x >> 4, z >> 4);
        if (pos == lastPos) return;

        lastPos = pos;
        lastChunk = level.getChunkSource().getChunkNow(x >> 4, z >> 4);
        lastHeights = lastChunk == null ? heights.get(pos) : null;
        sectionsLooked = false;
        lastSections = null;
    }

    /**
     * Read the blocks of some sections of unloaded chunks, where they're known.
     *
     * @param allowed The sections, by {@link LevelSections#key}.
     */
    void useSections(LongSet allowed) {
        allowedSections = allowed;
    }

    /**
     * Whether a block of a section we may read was looked at, but its section wasn't known: it was forgotten since we
     * checked, or never arrived. Its block was guessed.
     *
     * @return Whether one was.
     */
    boolean missedSection() {
        return missedSection;
    }

    @Override
    public boolean isLoaded(int chunkX, int chunkZ) {
        select(chunkX << 4, chunkZ << 4);
        return lastChunk != null;
    }

    @Override
    public BlockRadioInfo loadedBlock(int x, int y, int z) {
        var block = block(x, y, z);
        return block == null ? BlockRadioInfo.AIR : block;
    }

    @Override
    public LevelSections.@Nullable ChunkSections sections(long chunk) {
        return sections == null ? null : sections.get(chunk);
    }

    @Override
    public boolean request(long chunk, int sectionY) {
        return sections != null && sections.request(chunk, sectionY);
    }

    @Override
    public void readLive(long chunk, int sectionY) {
        if (sections != null) sections.readLive(chunk, sectionY);
    }

    /**
     * Say how to ask for chunks' heights, for {@link #requestHeights}.
     *
     * @param requester Asks for a chunk's heights, and says whether it will be fetched.
     */
    void requestHeightsWith(LongPredicate requester) {
        heightRequester = requester;
    }

    @Override
    public boolean requestHeights(long chunk) {
        return heightRequester.test(chunk);
    }

    @Override
    public boolean heightsKnown(long chunk) {
        return isKnown(ChunkPos.getX(chunk), ChunkPos.getZ(chunk));
    }

    /**
     * Check whether we know anything about the given chunk.
     *
     * @param chunkX The chunk's X coordinate.
     * @param chunkZ The chunk's Z coordinate.
     * @return Whether the chunk is loaded, or its heights are cached.
     */
    boolean isKnown(int chunkX, int chunkZ) {
        select(chunkX << 4, chunkZ << 4);
        return lastChunk != null || lastHeights != null;
    }

    @Override
    public int groundHeight(int x, int z) {
        select(x, z);
        var chunk = lastChunk;
        if (chunk != null) return chunk.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x & 15, z & 15) + 1;
        var heights = lastHeights;
        return heights == null ? UNKNOWN : heights.ground(x, z);
    }

    @Override
    public int surfaceHeight(int x, int z) {
        select(x, z);
        var chunk = lastChunk;
        if (chunk != null) {
            return Math.max(
                chunk.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x & 15, z & 15),
                chunk.getHeight(Heightmap.Types.WORLD_SURFACE, x & 15, z & 15)
            ) + 1;
        }
        var heights = lastHeights;
        return heights == null ? UNKNOWN : heights.surface(x, z);
    }

    @Override
    public int canopyHeight(int x, int z) {
        select(x, z);
        var chunk = lastChunk;
        if (chunk != null) return chunk.getHeight(Heightmap.Types.MOTION_BLOCKING, x & 15, z & 15) + 1;
        var heights = lastHeights;
        return heights == null ? UNKNOWN : heights.canopy(x, z);
    }

    @Override
    public int chunkTop(int chunkX, int chunkZ) {
        select(chunkX << 4, chunkZ << 4);
        // Loaded chunks are few, near the ends of a link, and their real blocks are walked.
        if (lastChunk != null) return UNKNOWN;
        var heights = lastHeights;
        return heights == null || !heights.isAvailable() ? NO_HEIGHTS : heights.top();
    }

    @Override
    public @Nullable BlockRadioInfo block(int x, int y, int z) {
        select(x, z);
        var chunk = lastChunk;
        if (chunk == null) return sectionBlock(x, y, z);
        if (y < minY || y > maxY) return BlockRadioInfo.AIR;

        var section = chunk.getSection(chunk.getSectionIndex(y));
        if (section.hasOnlyAir()) return BlockRadioInfo.AIR;
        return BlockRadioProperties.get(section.getBlockState(x & 15, y & 15, z & 15));
    }

    // A block of a chunk which isn't loaded, from its section, if we may read it and know it.
    private @Nullable BlockRadioInfo sectionBlock(int x, int y, int z) {
        if (allowedSections.isEmpty() || y < minY || y > maxY) return null;
        if (!allowedSections.contains(LevelSections.key(x >> 4, y >> 4, z >> 4))) return null;
        if (!sectionsLooked) {
            sectionsLooked = true;
            lastSections = sections == null ? null : sections.get(lastPos);
        }
        var known = lastSections;
        if (known == null || !known.knows(y >> 4)) {
            missedSection = true;
            return null;
        }
        var section = known.get(y >> 4);
        return section == null ? null : section.get(x, y, z);
    }
}
