// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import com.mojang.serialization.Codec;
import it.unimi.dsi.fastutil.ints.Int2ObjectMap;
import it.unimi.dsi.fastutil.ints.Int2ObjectMaps;
import it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap;
import it.unimi.dsi.fastutil.ints.IntOpenHashSet;
import it.unimi.dsi.fastutil.ints.IntSet;
import it.unimi.dsi.fastutil.longs.Long2ObjectLinkedOpenHashMap;
import it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap;
import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import net.minecraft.SharedConstants;
import net.minecraft.nbt.CompoundTag;
import net.minecraft.nbt.IntTag;
import net.minecraft.nbt.ListTag;
import net.minecraft.nbt.NbtOps;
import net.minecraft.nbt.NbtUtils;
import net.minecraft.nbt.StringTag;
import net.minecraft.nbt.visitors.CollectFields;
import net.minecraft.nbt.visitors.FieldSelector;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.PalettedContainer;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.util.ArrayList;
import java.util.concurrent.CompletableFuture;
import java.util.function.Function;

/**
 * The blocks of some sections of chunks in one level which aren't loaded, read from disk for links from a radio below
 * the ground: in a tunnel, a cave or a building (see {@link MissingSections}). Elsewhere, only a chunk's heights are
 * known once it unloads, and everything below its ground is taken to be rock, which a tunnel isn't.
 * <p>
 * Sections are read on the chunk IO thread, without loading the chunk, as its heights are (see
 * {@link HeightSource#DISK}), and only those links ask for: a section is 16 blocks tall, and a chunk of a tall world has
 * over a hundred. Lookups and insertions may happen on any thread.
 * <p>
 * When a chunk unloads, what we know of it may have changed while it was loaded, so it's taken again from the chunk:
 * the sections we knew, and those links from below the ground read while it was loaded (see {@link #readLive}). So a
 * phone riding through a tunnel doesn't send the links behind it to disk for the chunks it leaves. The rest are read
 * again (with what was just saved) if a link needs them.
 */
final class LevelSections {
    private static final Logger LOG = LoggerFactory.getLogger(LevelSections.class);

    /** How long to remember that we couldn't read a chunk, before trying again. */
    private static final long UNAVAILABLE_MILLIS = 60_000;

    /** How many chunks may be read (or waiting to be) at once. */
    static final int MAX_FETCHING = 64;

    /** How many loaded chunks to remember the sections links read in. */
    static final int MAX_LIVE_CHUNKS = 16384;

    private final Reader reader;
    private final Runnable onFetched;

    /** The most sections to remember. Guarded by {@code this}. */
    private int capacity;

    /** How many sections we remember: each chunk we couldn't read counts as one. Guarded by {@code this}. */
    private int size;

    /** What we know of each chunk, least recently used first. Guarded by {@code this}. */
    private final Long2ObjectLinkedOpenHashMap<ChunkSections> chunks = new Long2ObjectLinkedOpenHashMap<>();

    /** The sections asked for in each chunk, which haven't been read yet. Guarded by {@code this}. */
    private final Long2ObjectOpenHashMap<IntSet> wanted = new Long2ObjectOpenHashMap<>();

    /** The chunks being read, and which of their sections. Guarded by {@code this}. */
    private final Long2ObjectOpenHashMap<IntSet> fetching = new Long2ObjectOpenHashMap<>();

    /** The chunks being read which unloaded since we started: what's read may be older than what was saved. */
    private final LongOpenHashSet stale = new LongOpenHashSet();

    /**
     * The sections of loaded chunks which links from below the ground read lately, least recently first: those to keep
     * when the chunk unloads. Guarded by {@code this}.
     */
    private final Long2ObjectLinkedOpenHashMap<IntSet> live = new Long2ObjectLinkedOpenHashMap<>();

    /**
     * Reads sections of a chunk.
     */
    @FunctionalInterface
    interface Reader {
        /**
         * Read some sections of a chunk.
         *
         * @param chunkX The chunk's X coordinate.
         * @param chunkZ The chunk's Z coordinate.
         * @param ys     The sections to read, by their section Y.
         * @return The sections, by their section Y: each asked for, with {@code null} for one which couldn't be read.
         * Or {@code null} if the chunk couldn't be read at all.
         */
        CompletableFuture<@Nullable Int2ObjectMap<@Nullable SectionBlocks>> read(int chunkX, int chunkZ, IntSet ys);
    }

    /**
     * What we know of the sections of a chunk. This never changes once made: a new one replaces it.
     */
    static final class ChunkSections {
        private final Int2ObjectMap<@Nullable SectionBlocks> sections;
        private final boolean unavailable;
        private final long created;

        private ChunkSections(Int2ObjectMap<@Nullable SectionBlocks> sections, boolean unavailable, long created) {
            this.sections = sections;
            this.unavailable = unavailable;
            this.created = created;
        }

        /**
         * Whether we know about a section: its blocks, or that they can't be read.
         *
         * @param sectionY The section's Y.
         * @return Whether we know.
         */
        boolean knows(int sectionY) {
            return unavailable || sections.containsKey(sectionY);
        }

        /**
         * A section's blocks.
         *
         * @param sectionY The section's Y.
         * @return Its blocks, or {@code null} if we don't know them, or they couldn't be read.
         */
        @Nullable
        SectionBlocks get(int sectionY) {
            return sections.get(sectionY);
        }

        private int count() {
            return unavailable ? 1 : sections.size();
        }
    }

    /**
     * Make an empty set of sections.
     *
     * @param reader    Reads sections of chunks.
     * @param capacity  The most sections to remember.
     * @param onFetched Called, on any thread, each time a chunk we read arrives.
     */
    LevelSections(Reader reader, int capacity, Runnable onFetched) {
        this.reader = reader;
        this.capacity = capacity;
        this.onFetched = onFetched;
    }

    /**
     * A key for a section, to tell them apart in a set.
     *
     * @param chunkX   The chunk's X coordinate.
     * @param sectionY The section's Y.
     * @param chunkZ   The chunk's Z coordinate.
     * @return The key.
     */
    static long key(int chunkX, int sectionY, int chunkZ) {
        // 26 bits each way is ±33 million chunks; 12 bits ±2048 sections.
        return ((long) (chunkX & 0x3FFFFFF) << 38) | ((long) (chunkZ & 0x3FFFFFF) << 12) | (sectionY & 0xFFF);
    }

    /**
     * Change how many sections we remember at most, forgetting the least recently used chunks if there are more.
     *
     * @param capacity The most sections to remember.
     */
    synchronized void setCapacity(int capacity) {
        this.capacity = capacity;
        trim();
    }

    /**
     * How many sections we remember.
     *
     * @return The number of sections.
     */
    synchronized int size() {
        return size;
    }

    /**
     * What we know of a chunk's sections.
     *
     * @param chunk The chunk.
     * @return What we know, or {@code null} if nothing.
     */
    synchronized @Nullable ChunkSections get(long chunk) {
        var sections = chunks.getAndMoveToLast(chunk);
        if (sections != null && sections.unavailable && System.currentTimeMillis() - sections.created > UNAVAILABLE_MILLIS) {
            chunks.remove(chunk);
            size -= sections.count();
            return null;
        }
        return sections;
    }

    /**
     * Ask for a section to be read, unless we know it already. It's read once {@link #flush()} is called, with any
     * others asked for in its chunk.
     *
     * @param chunk    The chunk.
     * @param sectionY The section's Y.
     * @return Whether it's known, or will be read: {@code false} if we're reading as many chunks as we may, so it should
     * be asked for again later.
     */
    synchronized boolean request(long chunk, int sectionY) {
        var known = chunks.get(chunk);
        if (known != null && known.knows(sectionY)) return true;
        var reading = fetching.get(chunk);
        if (reading != null && reading.contains(sectionY)) return true;

        var ys = wanted.get(chunk);
        if (ys == null) {
            if (wanted.size() + fetching.size() >= MAX_FETCHING) return false;
            wanted.put(chunk, ys = new IntOpenHashSet(2));
        }
        ys.add(sectionY);
        return true;
    }

    /**
     * Start reading the sections asked for, each chunk's at once. A chunk which is being read already is read again
     * once it arrives, for the sections asked for since.
     */
    void flush() {
        var started = new ArrayList<Fetch>();
        synchronized (this) {
            var iterator = wanted.long2ObjectEntrySet().fastIterator();
            while (iterator.hasNext()) {
                var entry = iterator.next();
                var chunk = entry.getLongKey();
                if (fetching.containsKey(chunk)) continue;
                fetching.put(chunk, entry.getValue());
                started.add(new Fetch(chunk, entry.getValue()));
                iterator.remove();
            }
        }

        for (var fetch : started) {
            CompletableFuture<@Nullable Int2ObjectMap<@Nullable SectionBlocks>> future;
            try {
                future = reader.read(ChunkPos.getX(fetch.chunk), ChunkPos.getZ(fetch.chunk), fetch.ys);
            } catch (RuntimeException e) {
                future = CompletableFuture.failedFuture(e);
            }
            future.whenComplete((result, error) -> {
                if (error != null) LOG.warn("Failed to read blocks of chunk {}", ChunkPos.unpack(fetch.chunk), error);
                fetched(fetch.chunk, fetch.ys, error == null ? result : null);
                onFetched.run();
            });
        }
    }

    private record Fetch(long chunk, IntSet ys) {
    }

    private synchronized void fetched(long chunk, IntSet ys, @Nullable Int2ObjectMap<@Nullable SectionBlocks> result) {
        fetching.remove(chunk);
        // The chunk unloaded while it was being read: what we read may be from before it was last saved. Read it again
        // if it's asked for.
        if (stale.remove(chunk)) return;

        var existing = chunks.get(chunk);
        ChunkSections sections;
        if (result == null) {
            sections = new ChunkSections(Int2ObjectMaps.emptyMap(), true, System.currentTimeMillis());
        } else {
            var map = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>(existing == null || existing.unavailable ? Int2ObjectMaps.emptyMap() : existing.sections);
            for (var iterator = ys.iterator(); iterator.hasNext(); ) {
                var y = iterator.nextInt();
                map.put(y, result.get(y));
            }
            sections = new ChunkSections(map, false, System.currentTimeMillis());
        }
        put(chunk, existing, sections);
    }

    /**
     * Remember a section's blocks.
     *
     * @param chunk    The chunk.
     * @param sectionY The section's Y.
     * @param blocks   Its blocks.
     */
    synchronized void put(long chunk, int sectionY, SectionBlocks blocks) {
        var existing = chunks.get(chunk);
        var map = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>(existing == null || existing.unavailable ? Int2ObjectMaps.emptyMap() : existing.sections);
        map.put(sectionY, blocks);
        put(chunk, existing, new ChunkSections(map, false, System.currentTimeMillis()));
    }

    /**
     * Note that a link from below the ground read a section of a loaded chunk, so we keep it when the chunk unloads.
     *
     * @param chunk    The chunk.
     * @param sectionY The section's Y.
     */
    synchronized void readLive(long chunk, int sectionY) {
        var ys = live.getAndMoveToLast(chunk);
        if (ys == null) {
            live.putAndMoveToLast(chunk, ys = new IntOpenHashSet(2));
            if (live.size() > MAX_LIVE_CHUNKS) live.removeFirst();
        }
        ys.add(sectionY);
    }

    /**
     * A chunk is unloading: forget what we know of it, as it may have changed while it was loaded, and say which of its
     * sections to take from it again: those we knew, and those links read while it was loaded.
     *
     * @param chunk The chunk.
     * @return The sections to take, by their section Y. These must be {@linkplain #putAll put back}.
     */
    synchronized IntSet unloading(long chunk) {
        var ys = new IntOpenHashSet();
        var read = live.remove(chunk);
        if (read != null) ys.addAll(read);
        var existing = chunks.remove(chunk);
        if (existing != null) {
            size -= existing.count();
            if (!existing.unavailable) ys.addAll(existing.sections.keySet());
        }
        if (fetching.containsKey(chunk)) stale.add(chunk);
        return ys;
    }

    /**
     * Remember the sections taken from a chunk as it unloads, in place of anything we knew of it.
     *
     * @param chunk    The chunk.
     * @param sections Its sections, by their section Y.
     */
    synchronized void putAll(long chunk, Int2ObjectMap<SectionBlocks> sections) {
        if (sections.isEmpty()) return;
        var map = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>(sections.size());
        for (var entry : Int2ObjectMaps.fastIterable(sections)) map.put(entry.getIntKey(), entry.getValue());
        put(chunk, chunks.get(chunk), new ChunkSections(map, false, System.currentTimeMillis()));
    }

    private void put(long chunk, @Nullable ChunkSections existing, ChunkSections sections) {
        if (existing != null) size -= existing.count();
        chunks.putAndMoveToLast(chunk, sections);
        size += sections.count();
        trim();
    }

    /**
     * Forget what we know of a chunk, as it unloads: it may have changed while it was loaded.
     *
     * @param chunk The chunk.
     */
    synchronized void forget(long chunk) {
        var existing = chunks.remove(chunk);
        if (existing != null) size -= existing.count();
        if (fetching.containsKey(chunk)) stale.add(chunk);
    }

    private void trim() {
        while (size > capacity && !chunks.isEmpty()) size -= chunks.removeFirst().count();
    }

    /**
     * Reads sections from the chunks saved on disk, without loading them, on the chunk IO thread.
     *
     * @param level The level.
     * @return The reader.
     */
    static Reader disk(ServerLevel level) {
        var codec = level.palettedContainerFactory().blockStatesContainerCodec();
        return (chunkX, chunkZ, ys) -> {
            var fields = new CollectFields(
                new FieldSelector(StringTag.TYPE, "Status"),
                new FieldSelector(IntTag.TYPE, "DataVersion"),
                new FieldSelector(ListTag.TYPE, "sections")
            );
            return level.getChunkSource().chunkScanner().scanChunk(new ChunkPos(chunkX, chunkZ), fields)
                .thenApply(x -> fields.getResult() instanceof CompoundTag tag ? decode(tag, codec, ys, BlockRadioProperties::get) : null);
        };
    }

    /**
     * Read some sections of a chunk from its NBT.
     * <p>
     * A chunk saved by an older version of the game is read as it is, without upgrading it: each section whose block
     * states don't all parse any more (blocks renamed or removed since, or saved some other way) can't be read, so
     * stays unknown.
     *
     * @param chunk   The chunk's NBT, with at least its {@code Status}, {@code DataVersion} and {@code sections}.
     * @param codec   The codec for sections' block states.
     * @param ys      The sections to read, by their section Y.
     * @param mapping What each block state is, to radio.
     * @return The sections, by their section Y: each asked for, with {@code null} for one which couldn't be read. Or
     * {@code null} if the chunk isn't a finished one of this version or before.
     */
    static @Nullable Int2ObjectMap<@Nullable SectionBlocks> decode(
        CompoundTag chunk, Codec<PalettedContainer<BlockState>> codec, IntSet ys, Function<BlockState, BlockRadioInfo> mapping
    ) {
        if (!chunk.getStringOr("Status", "").equals("minecraft:full")) return null;
        if (NbtUtils.getDataVersion(chunk) > SharedConstants.getCurrentVersion().dataVersion().version()) return null;

        var result = new Int2ObjectOpenHashMap<@Nullable SectionBlocks>(ys.size());
        for (var entry : chunk.getListOrEmpty("sections")) {
            if (!(entry instanceof CompoundTag section)) continue;
            int y = section.getByteOr("Y", (byte) 0);
            if (!ys.contains(y)) continue;

            var states = section.getCompound("block_states").orElse(null);
            if (states == null) {
                result.put(y, SectionBlocks.AIR);
                continue;
            }
            var container = codec.parse(NbtOps.INSTANCE, states).result().orElse(null);
            result.put(y, container == null ? null : SectionBlocks.of(container, mapping));
        }

        // Chunks don't save their empty sections.
        for (var iterator = ys.iterator(); iterator.hasNext(); ) {
            var y = iterator.nextInt();
            if (!result.containsKey(y)) result.put(y, SectionBlocks.AIR);
        }
        return result;
    }
}
