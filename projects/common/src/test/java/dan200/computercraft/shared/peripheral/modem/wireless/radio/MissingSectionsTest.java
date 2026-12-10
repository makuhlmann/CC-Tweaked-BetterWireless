// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import it.unimi.dsi.fastutil.ints.Int2ObjectMap;
import it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap;
import it.unimi.dsi.fastutil.ints.IntSet;
import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import net.minecraft.world.level.ChunkPos;
import org.jspecify.annotations.Nullable;
import org.junit.jupiter.api.Test;

import java.util.concurrent.CompletableFuture;

import static org.junit.jupiter.api.Assertions.*;

class MissingSectionsTest {
    private static final int GROUND = 100;
    private static final int TUNNEL = 50;
    private static final RadioEnvironment ENV = RadioEnvironment.DEFAULT;
    private static final double CAP = 150;
    private static final BlockRadioInfo ROCK = BlockRadioInfo.full(RadioMaterial.ROCK);

    /**
     * Flat ground at {@link #GROUND}, with a tunnel along X at {@link #TUNNEL}, from X 0 up to {@link #tunnelEnd}. Chunks
     * west of X 32 are loaded; the rest are read through a {@link LevelSections} whose reads we answer from the same
     * world.
     */
    private static class World implements MissingSections.Lookup, LevelSections.Reader {
        final LevelSections sections = new LevelSections(this, 1 << 16, () -> { });
        final LongOpenHashSet read = new LongOpenHashSet();
        int tunnelEnd = 2000;
        boolean unreadable;
        /** How high the ground is over the tunnel, east of X 600: a valley, where the tunnel comes out. */
        int valley = GROUND;
        /** Whether the tunnel turns north at X 300, rather than going straight on. */
        boolean bend;
        /** Chunks whose heights aren't known until asked for, and those which have been. */
        java.util.function.LongPredicate hidden = chunk -> false;
        final LongOpenHashSet heightsAsked = new LongOpenHashSet();
        final LongOpenHashSet heightsKnown = new LongOpenHashSet();

        boolean isTunnel(int x, int y, int z) {
            if (y < TUNNEL || y >= TUNNEL + 3) return false;
            if (bend) return (x >= 0 && x <= 301 && z >= -1 && z <= 1) || (x >= 299 && x <= 301 && z >= -1 && z < 300);
            return x >= 0 && x < tunnelEnd && z >= -1 && z <= 1;
        }

        BlockRadioInfo blockAt(int x, int y, int z) {
            if (y >= groundHeight(x, z) || isTunnel(x, y, z)) return BlockRadioInfo.AIR;
            return ROCK;
        }

        @Override
        public boolean isLoaded(int chunkX, int chunkZ) {
            return chunkX < 2;
        }

        @Override
        public BlockRadioInfo loadedBlock(int x, int y, int z) {
            return blockAt(x, y, z);
        }

        @Override
        public int groundHeight(int x, int z) {
            var chunk = ChunkPos.pack(x >> 4, z >> 4);
            if (hidden.test(chunk) && !heightsKnown.contains(chunk)) return TerrainView.UNKNOWN;
            return x >= 600 ? valley : GROUND;
        }

        @Override
        public boolean requestHeights(long chunk) {
            heightsAsked.add(chunk);
            return true;
        }

        @Override
        public boolean heightsKnown(long chunk) {
            return !hidden.test(chunk) || heightsKnown.contains(chunk);
        }

        @Override
        public LevelSections.@Nullable ChunkSections sections(long chunk) {
            return sections.get(chunk);
        }

        @Override
        public boolean request(long chunk, int sectionY) {
            return sections.request(chunk, sectionY);
        }

        @Override
        public void readLive(long chunk, int sectionY) {
            sections.readLive(chunk, sectionY);
        }

        @Override
        public CompletableFuture<@Nullable Int2ObjectMap<@Nullable SectionBlocks>> read(int chunkX, int chunkZ, IntSet ys) {
            read.add(ChunkPos.pack(chunkX, chunkZ));
            if (unreadable) return CompletableFuture.completedFuture(null);
            var result = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>();
            for (var iterator = ys.iterator(); iterator.hasNext(); ) {
                var y = iterator.nextInt();
                result.put(y, section(chunkX, y, chunkZ));
            }
            return CompletableFuture.completedFuture(result);
        }

        private SectionBlocks section(int chunkX, int sectionY, int chunkZ) {
            return new FakeSection(this, chunkX, sectionY, chunkZ).snapshot();
        }

        // Walk until every section is known, as the service would over several ticks.
        boolean settle(MissingSections missing) {
            for (var i = 0; i < 1000; i++) {
                var complete = missing.update(this, CAP, ENV);
                sections.flush();
                heightsKnown.addAll(heightsAsked);
                if (complete) return true;
            }
            return false;
        }
    }

    // Builds a snapshot of a section of the world.
    private record FakeSection(World world, int chunkX, int sectionY, int chunkZ) {
        SectionBlocks snapshot() {
            var blocks = new BlockRadioInfo[16 * 16 * 16];
            var uniform = true;
            for (var i = 0; i < blocks.length; i++) {
                blocks[i] = world.blockAt(chunkX * 16 + (i & 15), sectionY * 16 + (i >> 8), chunkZ * 16 + ((i >> 4) & 15));
                if (!blocks[i].equals(blocks[0])) uniform = false;
            }
            return uniform ? SectionBlocks.uniform(blocks[0]) : SectionBlocks.of(blocks);
        }
    }

    private static MissingSections missing(World world, double fromX, double toX) {
        var missing = MissingSections.of(
            new Heights(world), new double[]{ fromX, TUNNEL + 1.5, 0.5 }, new double[]{ toX, TUNNEL + 1.5, 0.5 }
        );
        assertNotNull(missing);
        return missing;
    }

    // The world's heights, as a TerrainView.
    private record Heights(World world) implements TerrainView {
        @Override
        public int groundHeight(int x, int z) {
            return world.groundHeight(x, z);
        }

        @Override
        public int surfaceHeight(int x, int z) {
            return world.groundHeight(x, z);
        }

        @Override
        public BlockRadioInfo block(int x, int y, int z) {
            return world.blockAt(x, y, z);
        }
    }

    @Test
    void readsTheSectionsAlongATunnel() {
        var world = new World();
        var missing = missing(world, 0.5, 1000.5);
        assertTrue(world.settle(missing));

        // The tunnel's sections in each unloaded chunk it passes through, and nothing else. The tunnel is across Z 0,
        // so the walls of its north side are in the chunks to the north, where the trace looks for them.
        for (var chunkX = 2; chunkX <= 1000 / 16; chunkX++) {
            assertTrue(missing.allowed().contains(LevelSections.key(chunkX, TUNNEL >> 4, 0)), "Chunk " + chunkX);
            assertTrue(missing.allowed().contains(LevelSections.key(chunkX, TUNNEL >> 4, -1)), "Chunk " + chunkX + " north");
            assertTrue(world.read.contains(ChunkPos.pack(chunkX, 0)), "Chunk " + chunkX);
        }
        assertFalse(missing.allowed().contains(LevelSections.key(1, TUNNEL >> 4, 0)), "Loaded chunks are read live");
        assertEquals(2 * (1000 / 16 - 1), missing.allowed().size());
        // And kept when they unload.
        assertEquals(IntSet.of(TUNNEL >> 4), world.sections.unloading(ChunkPos.pack(1, 0)));
    }

    @Test
    void asksForSoManySectionsAtOnce() {
        // Both radios are in the tunnel: each asks for as many ahead of it.
        var world = new World();
        var missing = missing(world, 0.5, 1000.5);
        assertFalse(missing.update(world, CAP, ENV));
        world.sections.flush();
        assertEquals(2 * MissingSections.LOOKAHEAD, world.read.size());
    }

    @Test
    void stopsWhereTheSignalIsLost() {
        // The tunnel ends 200 blocks in, and there's rock beyond.
        var world = new World();
        world.tunnelEnd = 200;
        var missing = missing(world, 0.5, 2000.5);
        assertTrue(world.settle(missing));
        // The tunnel, and what was asked for ahead before the rock was known, from each end.
        assertTrue(world.read.size() < 200 / 16 + 2 * MissingSections.LOOKAHEAD + 8, "Read " + world.read.size() + " chunks");
    }

    @Test
    void sectionsWhichCantBeReadAreRock() {
        var world = new World();
        world.unreadable = true;
        var missing = missing(world, 0.5, 2000.5);
        assertTrue(world.settle(missing));
        // What was asked for ahead before any arrived, from each end, and by the search for a way along the tunnel.
        assertTrue(
            world.read.size() <= 2 * MissingSections.LOOKAHEAD + MissingSections.CORRIDOR_LOOKAHEAD, "Read " + world.read.size() + " chunks"
        );
    }

    @Test
    void stopsWhereTheRayComesOutAboveTheGround() {
        // The ground drops below the tunnel 600 blocks in: from there, it's outdoors.
        var world = new World();
        world.valley = TUNNEL;
        var missing = missing(world, 0.5, 1000.5);
        assertTrue(world.settle(missing));
        assertFalse(world.read.contains(ChunkPos.pack(600 / 16 + 1, 0)));
        assertTrue(world.read.contains(ChunkPos.pack(600 / 16 - 1, 0)));
    }

    @Test
    void radiosBeneathACeilingReadNothing() {
        var world = new World();
        TerrainView ceiling = new TerrainView() {
            @Override
            public int groundHeight(int x, int z) {
                return GROUND;
            }

            @Override
            public int surfaceHeight(int x, int z) {
                return GROUND;
            }

            @Override
            public BlockRadioInfo block(int x, int y, int z) {
                return world.blockAt(x, y, z);
            }

            @Override
            public int ceilingHeight() {
                return GROUND;
            }
        };
        assertNull(MissingSections.of(ceiling, new double[]{ 0.5, TUNNEL + 1.5, 0.5 }, new double[]{ 1000.5, TUNNEL + 1.5, 0.5 }));
    }

    @Test
    void readsTheSectionsRoundABend() {
        // Both ends are underground and the straight way between them is rock: the way round the bend is searched for.
        var world = new World();
        world.bend = true;
        var missing = MissingSections.of(new Heights(world), new double[]{ 0.5, TUNNEL + 1.5, 0.5 }, new double[]{ 300.5, TUNNEL + 1.5, 290.5 });
        assertNotNull(missing);
        assertTrue(world.settle(missing));
        assertNull(missing.mouthLink());
        for (var chunkX = 2; chunkX <= 300 / 16; chunkX++) {
            assertTrue(missing.allowed().contains(LevelSections.key(chunkX, TUNNEL >> 4, 0)), "Along X, chunk " + chunkX);
        }
        for (var chunkZ = 1; chunkZ < 290 / 16; chunkZ++) {
            assertTrue(missing.allowed().contains(LevelSections.key(300 >> 4, TUNNEL >> 4, chunkZ)), "Along Z, chunk " + chunkZ);
        }

        // And the trace finds the same way, from what was read.
        var terrain = new Known(world, missing);
        var path = PropagationModel.trace(0.5, TUNNEL + 1.5, 0.5, 300.5, TUNNEL + 1.5, 290.5, 200, ENV, terrain);
        assertNotNull(path.corridor());
        assertTrue(path.evaluate(1800).corridor() < 200, "Round the bend: " + path.evaluate(1800));
    }

    @Test
    void waitsForHeightsOffTheStraightLine() {
        // The search round the bend goes north along X 300, where no chunk's heights are known: it asks for them.
        var world = new World();
        world.bend = true;
        world.hidden = chunk -> ChunkPos.getX(chunk) == 300 >> 4 && ChunkPos.getZ(chunk) >= 2;
        var missing = MissingSections.of(new Heights(world), new double[]{ 0.5, TUNNEL + 1.5, 0.5 }, new double[]{ 300.5, TUNNEL + 1.5, 120.5 });
        assertNotNull(missing);
        assertFalse(missing.update(world, CAP, ENV), "Waits for them");
        assertTrue(world.settle(missing));
        assertFalse(world.heightsAsked.isEmpty(), "Asked for heights");

        var path = PropagationModel.trace(0.5, TUNNEL + 1.5, 0.5, 300.5, TUNNEL + 1.5, 120.5, 200, ENV, new Known(world, missing));
        assertNotNull(path.corridor());
    }

    @Test
    void waitsForWhatItAskedFor() {
        var world = new World() {
            int asked;

            @Override
            public boolean request(long chunk, int sectionY) {
                asked++;
                return super.request(chunk, sectionY);
            }
        };
        world.bend = true;
        var missing = MissingSections.of(new Heights(world), new double[]{ 0.5, TUNNEL + 1.5, 0.5 }, new double[]{ 300.5, TUNNEL + 1.5, 290.5 });
        assertNotNull(missing);
        assertFalse(missing.update(world, CAP, ENV));
        var asked = world.asked;
        assertTrue(asked > 0);
        // Nothing has been read yet (it isn't flushed): so nothing is walked again, and nothing more asked for.
        assertFalse(missing.update(world, CAP, ENV));
        assertEquals(asked, world.asked);
    }

    // The world as the trace sees it: loaded chunks, and the sections a walk allowed it to read.
    private record Known(World world, MissingSections missing) implements TerrainView {
        @Override
        public int groundHeight(int x, int z) {
            return world.groundHeight(x, z);
        }

        @Override
        public int surfaceHeight(int x, int z) {
            return world.groundHeight(x, z);
        }

        @Override
        public @org.jspecify.annotations.Nullable BlockRadioInfo block(int x, int y, int z) {
            if (world.isLoaded(x >> 4, z >> 4)) return world.blockAt(x, y, z);
            if (!missing.allowed().contains(LevelSections.key(x >> 4, y >> 4, z >> 4))) return null;
            var sections = world.sections.get(ChunkPos.pack(x >> 4, z >> 4));
            var section = sections == null ? null : sections.get(y >> 4);
            return section == null ? null : section.get(x, y, z);
        }
    }

    @Test
    void radiosAboveTheGroundReadNothing() {
        var world = new World();
        assertNull(MissingSections.of(
            new Heights(world), new double[]{ 0.5, GROUND + 1.5, 0.5 }, new double[]{ 1000.5, GROUND + 1.5, 0.5 }
        ));
    }
}
