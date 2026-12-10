// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import it.unimi.dsi.fastutil.ints.Int2ObjectMap;
import it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap;
import it.unimi.dsi.fastutil.ints.IntSet;
import it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap;
import net.minecraft.world.level.ChunkPos;
import org.jspecify.annotations.Nullable;
import org.junit.jupiter.api.Test;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CompletableFuture;

import static org.junit.jupiter.api.Assertions.*;

class LevelSectionsTest {
    private static final long CHUNK = ChunkPos.pack(3, -7);
    private static final SectionBlocks ROCK = SectionBlocks.uniform(BlockRadioInfo.full(RadioMaterial.ROCK));

    /** A reader which answers when we say. */
    private static final class Pending implements LevelSections.Reader {
        final Long2ObjectOpenHashMap<CompletableFuture<@Nullable Int2ObjectMap<@Nullable SectionBlocks>>> reading = new Long2ObjectOpenHashMap<>();
        final List<IntSet> asked = new ArrayList<>();

        @Override
        public CompletableFuture<@Nullable Int2ObjectMap<@Nullable SectionBlocks>> read(int chunkX, int chunkZ, IntSet ys) {
            asked.add(ys);
            var future = new CompletableFuture<@Nullable Int2ObjectMap<@Nullable SectionBlocks>>();
            reading.put(ChunkPos.pack(chunkX, chunkZ), future);
            return future;
        }

        void answer(long chunk, int... ys) {
            var result = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>();
            for (var y : ys) result.put(y, ROCK);
            reading.remove(chunk).complete(result);
        }
    }

    @Test
    void readsTheSectionsAskedForInAChunkAtOnce() {
        var reader = new Pending();
        var fetched = new int[1];
        var sections = new LevelSections(reader, 1024, () -> fetched[0]++);

        assertTrue(sections.request(CHUNK, 2));
        assertTrue(sections.request(CHUNK, 3));
        assertTrue(reader.asked.isEmpty(), "Nothing is read before flushing");
        sections.flush();
        assertEquals(1, reader.asked.size());
        assertEquals(IntSet.of(2, 3), reader.asked.get(0));

        // Asking again while it's being read doesn't read it again.
        assertTrue(sections.request(CHUNK, 2));
        sections.flush();
        assertEquals(1, reader.asked.size());

        reader.answer(CHUNK, 2, 3);
        assertEquals(1, fetched[0]);
        var known = sections.get(CHUNK);
        assertNotNull(known);
        assertTrue(known.knows(2));
        assertSame(ROCK, known.get(2));
        assertFalse(known.knows(4));
        assertEquals(2, sections.size());
    }

    @Test
    void aSectionAskedForWhileReadingIsReadNext() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        sections.request(CHUNK, 2);
        sections.flush();
        sections.request(CHUNK, 5);
        sections.flush();
        assertEquals(1, reader.asked.size(), "Waits for the first read");

        reader.answer(CHUNK, 2);
        sections.flush();
        assertEquals(2, reader.asked.size());
        assertEquals(IntSet.of(5), reader.asked.get(1));
        reader.answer(CHUNK, 5);

        var known = sections.get(CHUNK);
        assertNotNull(known);
        assertTrue(known.knows(2) && known.knows(5), "Keeps what it read before");
    }

    @Test
    void aSectionWhichCantBeReadIsKnownToBeUnreadable() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        sections.request(CHUNK, 2);
        sections.flush();
        var result = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>();
        result.put(2, null);
        reader.reading.remove(CHUNK).complete(result);

        var known = sections.get(CHUNK);
        assertNotNull(known);
        assertTrue(known.knows(2));
        assertNull(known.get(2));
    }

    @Test
    void aChunkWhichCantBeReadIsKnownThroughout() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        sections.request(CHUNK, 2);
        sections.flush();
        reader.reading.remove(CHUNK).complete(null);

        var known = sections.get(CHUNK);
        assertNotNull(known);
        assertTrue(known.knows(2) && known.knows(-30), "Nothing to read there");
        assertNull(known.get(2));
        assertTrue(sections.request(CHUNK, 9));
        sections.flush();
        assertEquals(1, reader.asked.size(), "Not read again");
    }

    @Test
    void aChunkWhichUnloadsWhileBeingReadIsReadAgain() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        sections.request(CHUNK, 2);
        sections.flush();
        sections.forget(CHUNK);
        reader.answer(CHUNK, 2);
        assertNull(sections.get(CHUNK), "What was read may be from before it was saved");

        sections.request(CHUNK, 2);
        sections.flush();
        assertEquals(2, reader.asked.size());
    }

    @Test
    void forgetsAChunkAsItUnloads() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        sections.put(CHUNK, 2, ROCK);
        assertNotNull(sections.get(CHUNK));
        sections.forget(CHUNK);
        assertNull(sections.get(CHUNK));
        assertEquals(0, sections.size());
    }

    @Test
    void keepsWhatLinksUseWhenAChunkUnloads() {
        var sections = new LevelSections(new Pending(), 1024, () -> { });
        // Known from before it loaded, and read live by a link while it was loaded.
        sections.put(CHUNK, 2, ROCK);
        sections.readLive(CHUNK, 3);
        sections.readLive(CHUNK, 3);
        sections.readLive(ChunkPos.pack(9, 9), 1);

        var keep = sections.unloading(CHUNK);
        assertEquals(IntSet.of(2, 3), keep);
        assertNull(sections.get(CHUNK), "Forgotten until it's taken again");
        assertEquals(0, sections.size());

        var taken = new Int2ObjectOpenHashMap<SectionBlocks>();
        taken.put(2, SectionBlocks.AIR);
        taken.put(3, ROCK);
        sections.putAll(CHUNK, taken);
        var known = sections.get(CHUNK);
        assertNotNull(known);
        assertSame(SectionBlocks.AIR, known.get(2), "What it is now");
        assertSame(ROCK, known.get(3));
        assertEquals(2, sections.size());

        // Once only: links read it again live if it loads again.
        assertEquals(IntSet.of(2, 3), sections.unloading(CHUNK));
        assertEquals(IntSet.of(), sections.unloading(CHUNK));
    }

    @Test
    void aChunkTakenAsItUnloadsIsntOverwrittenByAnOlderRead() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        sections.request(CHUNK, 2);
        sections.flush();
        sections.readLive(CHUNK, 2);
        sections.unloading(CHUNK);
        var taken = new Int2ObjectOpenHashMap<SectionBlocks>();
        taken.put(2, SectionBlocks.AIR);
        sections.putAll(CHUNK, taken);

        reader.answer(CHUNK, 2);
        var known = sections.get(CHUNK);
        assertNotNull(known);
        assertSame(SectionBlocks.AIR, known.get(2));
    }

    @Test
    void forgetsTheLeastRecentlyUsedChunks() {
        var sections = new LevelSections(new Pending(), 4, () -> { });
        var a = ChunkPos.pack(0, 0);
        var b = ChunkPos.pack(1, 0);
        var c = ChunkPos.pack(2, 0);
        sections.put(a, 1, ROCK);
        sections.put(a, 2, ROCK);
        sections.put(b, 1, ROCK);
        sections.put(b, 2, ROCK);
        sections.get(a);
        sections.put(c, 1, ROCK);
        assertNull(sections.get(b), "Least recently used");
        assertNotNull(sections.get(a));
        assertNotNull(sections.get(c));
        assertEquals(3, sections.size());
    }

    @Test
    void readsOnlySoManyChunksAtOnce() {
        var reader = new Pending();
        var sections = new LevelSections(reader, 1024, () -> { });
        for (var i = 0; i < LevelSections.MAX_FETCHING; i++) assertTrue(sections.request(ChunkPos.pack(i, 0), 0));
        assertFalse(sections.request(ChunkPos.pack(-1, 0), 0));
        assertTrue(sections.request(ChunkPos.pack(0, 0), 1), "Another section of a chunk already asked for");
        sections.flush();
        reader.answer(ChunkPos.pack(0, 0), 0, 1);
        assertTrue(sections.request(ChunkPos.pack(-1, 0), 0));
    }

    @Test
    void keysTellSectionsApart() {
        assertNotEquals(LevelSections.key(1, 2, 3), LevelSections.key(3, 2, 1));
        assertNotEquals(LevelSections.key(-1, 2, 3), LevelSections.key(1, 2, 3));
        assertNotEquals(LevelSections.key(1, -2, 3), LevelSections.key(1, 2, 3));
        assertNotEquals(LevelSections.key(1, 2, -3), LevelSections.key(1, 2, 3));
        // Sable keeps its objects' blocks around X/Z 20,480,000.
        assertNotEquals(LevelSections.key(1_280_000, 4, 1_280_000), LevelSections.key(1_280_000, 4, 1_280_001));
    }
}
