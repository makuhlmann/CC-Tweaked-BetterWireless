// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import it.unimi.dsi.fastutil.longs.LongSet;
import it.unimi.dsi.fastutil.longs.LongSets;
import net.minecraft.world.level.ChunkPos;
import org.jspecify.annotations.Nullable;

import java.util.ArrayList;
import java.util.List;

/**
 * The sections of unloaded chunks whose blocks a link waits for before it's traced, as one of its radios is below the
 * ground: in a tunnel, a cave or a building. Where a chunk isn't loaded, the model only has its heights, and takes all
 * that's below its ground to be rock, which a tunnel isn't (see {@link LevelSections}).
 * <p>
 * From each such radio, we walk along the link while the ray stays below the ground, as the trace will, and ask for the
 * sections it passes through in chunks which aren't loaded. The walk stops once the ray comes out above the ground (a
 * hill further along is rock, as it would be anyway), or once the signal would be lost however far it's traced. A
 * section which can't be read counts as rock, as the trace will take it to be, so walks into terrain nobody has saved
 * stop soon. While the walk meets sections we don't know yet, it takes them to be open and goes on, asking for those
 * ahead too, up to {@link #LOOKAHEAD} at once: a long tunnel would otherwise need a round trip to disk for each.
 * <p>
 * The trace only reads the sections the last walk passed through ({@link #allowed()}): what other links happened to
 * read must not change this one's path.
 * <p>
 * From a radio underground whose straight way is blocked, the trace looks for a way along tunnels (see
 * {@link CorridorSearch}): round their bends, or out of a mouth. So the same search is run here first, reading the
 * sections it needs: one which it meets and doesn't know stops it (once the rays from where it is have all been cast),
 * and it asks for that, and those ahead along the ray which met it. Once it gets all the way, a way out of a mouth needs
 * the heights between the mouth and the other end too ({@link #mouthLink()}).
 * <p>
 * A walk which asked for sections isn't walked again until one of them has arrived: links are looked at again each time
 * anything arrives, and the search can read thousands of blocks.
 */
final class MissingSections {
    /** How many sections we don't know to ask for at once, along each radio's ray. */
    static final int LOOKAHEAD = 16;

    /** How much of the ray near each antenna the trace ignores, in blocks (see {@code PropagationModel}). */
    private static final double MOUNT_CLEARANCE = 1.0;

    private static final BlockRadioInfo ROCK = BlockRadioInfo.full(RadioMaterial.ROCK);

    /** What the walk needs to know of the world. */
    interface Lookup {
        /**
         * Whether a chunk is loaded.
         *
         * @param chunkX The chunk's X coordinate.
         * @param chunkZ The chunk's Z coordinate.
         * @return Whether it's loaded.
         */
        boolean isLoaded(int chunkX, int chunkZ);

        /**
         * A block of a loaded chunk.
         *
         * @param x The block's X position.
         * @param y The block's Y position.
         * @param z The block's Z position.
         * @return Its properties.
         */
        BlockRadioInfo loadedBlock(int x, int y, int z);

        /**
         * The ground height of a column (see {@link TerrainView#groundHeight}).
         *
         * @param x The column's X position.
         * @param z The column's Z position.
         * @return The height, or {@link TerrainView#UNKNOWN}.
         */
        int groundHeight(int x, int z);

        /**
         * What we know of the sections of a chunk which isn't loaded.
         *
         * @param chunk The chunk.
         * @return What we know, or {@code null}.
         */
        LevelSections.@Nullable ChunkSections sections(long chunk);

        /**
         * Ask for a section to be read.
         *
         * @param chunk    The chunk.
         * @param sectionY The section's Y.
         * @return Whether it will be: {@code false} if we should ask again later.
         */
        boolean request(long chunk, int sectionY);

        /**
         * Note that the walk passed through a section of a loaded chunk, to keep it when the chunk unloads.
         *
         * @param chunk    The chunk.
         * @param sectionY The section's Y.
         */
        default void readLive(long chunk, int sectionY) {
        }

        /**
         * Ask for a chunk's heights.
         *
         * @param chunk The chunk.
         * @return Whether they will be: {@code false} if we should ask again later.
         */
        default boolean requestHeights(long chunk) {
            return false;
        }

        /**
         * Whether a chunk's heights are known (or known not to be).
         *
         * @param chunk The chunk.
         * @return Whether they are.
         */
        default boolean heightsKnown(long chunk) {
            return true;
        }
    }

    /** How many sections the search for a way along tunnels may ask for at once. */
    static final int CORRIDOR_LOOKAHEAD = 32;

    /** How far ahead along a ray to ask for sections, once it meets one we don't know, in blocks. */
    private static final int AHEAD = 48;

    /** Each enclosed radio and the other end: {@code x, y, z} of each. */
    private final List<double[]> rays;
    /** The radio underground to look for a way along tunnels from, and the other end, or {@code null}. */
    private final double @Nullable [] corridor;
    private LongSet allowed = LongSets.EMPTY_SET;

    /**
     * The sections the last walk asked for, as {@code chunk, sectionY}, and the chunks whose heights it asked for, as
     * {@code chunk, Integer.MIN_VALUE}; and whether it was refused any.
     */
    private List<long[]> pending = List.of();
    private boolean refused;
    private double @Nullable [] mouthLink;

    private MissingSections(List<double[]> rays, double @Nullable [] corridor) {
        this.rays = rays;
        this.corridor = corridor;
    }

    /**
     * Find which of a link's radios are below the ground.
     *
     * @param terrain The terrain.
     * @param a       One antenna's position: {@code x, y, z}.
     * @param b       The other's.
     * @return The sections the link may wait for, or {@code null} if neither radio is below the ground.
     */
    static @Nullable MissingSections of(TerrainView terrain, double[] a, double[] b) {
        var rays = new ArrayList<double[]>(2);
        if (PropagationModel.isEnclosed(terrain, a[0], a[1], a[2])) rays.add(new double[]{ a[0], a[1], a[2], b[0], b[1], b[2] });
        if (PropagationModel.isEnclosed(terrain, b[0], b[1], b[2])) rays.add(new double[]{ b[0], b[1], b[2], a[0], a[1], a[2] });
        if (rays.isEmpty()) return null;

        // As the trace will choose it.
        var start = PropagationModel.corridorStart(terrain, a[0], a[1], a[2], b[0], b[1], b[2]);
        var corridor = start < 0 ? null : start == 0
            ? new double[]{ a[0], a[1], a[2], b[0], b[1], b[2] }
            : new double[]{ b[0], b[1], b[2], a[0], a[1], a[2] };
        return new MissingSections(rays, corridor);
    }

    /**
     * Where the way along tunnels the last walk found comes out of a tunnel's mouth, and where the other end is, if it
     * does: the link waits for the heights between them too.
     *
     * @return The mouth and the other end, {@code x, y, z} of each, or {@code null}.
     */
    double @Nullable [] mouthLink() {
        return mouthLink;
    }

    /**
     * The sections the trace may read: those of chunks which aren't loaded that the last walk passed through.
     *
     * @return The sections, by {@link LevelSections#key}.
     */
    LongSet allowed() {
        return allowed;
    }

    /**
     * Walk the link from each radio below the ground again, asking for any sections we don't know yet.
     *
     * @param lookup What we know of the world.
     * @param cap    The loss at which the signal is lost however far the link is traced, at each material's least
     *               attenuation, in dB.
     * @param env    The model parameters.
     * @return Whether every section the walks passed through is known (or known to be unreadable).
     */
    boolean update(Lookup lookup, double cap, RadioEnvironment env) {
        // Nothing we asked for has arrived (and we weren't refused any): walking again would find the same.
        if (!pending.isEmpty() && !refused && !anyArrived(lookup)) return false;

        var pass = new Pass(lookup);
        var complete = true;
        for (var ray : rays) {
            var walk = new Walk(pass, cap, env, ray);
            VoxelRay.traverse(ray[0], ray[1], ray[2], ray[3], ray[4], ray[5], walk.length, walk);
            if (walk.missing > 0) complete = false;
        }

        double[] mouth = null;
        var corridor = this.corridor;
        if (corridor != null) {
            var world = new SearchWorld(pass);
            var result = CorridorSearch.find(
                world, new double[]{ corridor[0], corridor[1], corridor[2] }, new double[]{ corridor[3], corridor[4], corridor[5] }, env
            );
            if (result.outcome() == CorridorSearch.Outcome.INCOMPLETE || world.missing > 0) complete = false;
            var found = result.corridor();
            var at = found == null ? null : found.mouth();
            if (at != null) mouth = new double[]{ at[0], at[1], at[2], corridor[3], corridor[4], corridor[5] };
        }

        allowed = pass.allowed;
        pending = pass.pending;
        refused = pass.refused;
        mouthLink = complete ? mouth : null;
        return complete;
    }

    private boolean anyArrived(Lookup lookup) {
        for (var section : pending) {
            if (section[1] == Integer.MIN_VALUE) {
                if (lookup.heightsKnown(section[0])) return true;
                continue;
            }
            var known = lookup.sections(section[0]);
            if (known != null && known.knows((int) section[1])) return true;
        }
        return false;
    }

    /** What one walk along a link (and search for a way along tunnels) reads and asks for. */
    private static final class Pass {
        final Lookup lookup;
        final LongOpenHashSet allowed = new LongOpenHashSet();
        final List<long[]> pending = new ArrayList<>();
        boolean refused;

        Pass(Lookup lookup) {
            this.lookup = lookup;
        }

        boolean request(long chunk, int sectionY) {
            var asked = lookup.request(chunk, sectionY);
            if (asked) {
                pending.add(new long[]{ chunk, sectionY });
            } else {
                refused = true;
            }
            return asked;
        }

        boolean requestHeights(long chunk) {
            var asked = lookup.requestHeights(chunk);
            if (asked) {
                pending.add(new long[]{ chunk, Integer.MIN_VALUE });
            } else {
                refused = true;
            }
            return asked;
        }
    }

    /**
     * The world as the search for a way along tunnels sees it, before the link is traced: a block it doesn't know is
     * asked for (and it stops), and one which can't be read is rock, as in the trace.
     */
    private static final class SearchWorld implements CorridorSearch.World {
        private final Pass pass;
        private final Lookup lookup;
        private final LongOpenHashSet asked = new LongOpenHashSet();
        private final LongOpenHashSet askedHeights = new LongOpenHashSet();
        private long lastLive = Long.MAX_VALUE;
        int missing;

        SearchWorld(Pass pass) {
            this.pass = pass;
            lookup = pass.lookup;
        }

        @Override
        public @Nullable BlockRadioInfo block(int x, int y, int z) {
            var chunkX = x >> 4;
            var chunkZ = z >> 4;
            var sectionY = y >> 4;
            var key = LevelSections.key(chunkX, sectionY, chunkZ);
            if (lookup.isLoaded(chunkX, chunkZ)) {
                if (key != lastLive) {
                    lastLive = key;
                    lookup.readLive(ChunkPos.pack(chunkX, chunkZ), sectionY);
                }
                return lookup.loadedBlock(x, y, z);
            }

            pass.allowed.add(key);
            var chunk = ChunkPos.pack(chunkX, chunkZ);
            var sections = lookup.sections(chunk);
            if (sections != null && sections.knows(sectionY)) {
                var section = sections.get(sectionY);
                return section == null ? ROCK : section.get(x, y, z);
            }
            ask(chunk, sectionY, key);
            return null;
        }

        @Override
        public int groundHeight(int x, int z) {
            return lookup.groundHeight(x, z);
        }

        @Override
        public void unknown(int x, int y, int z, double dx, double dy, double dz) {
            // And those further along the way the ray was going, which it would meet next.
            var length = Math.sqrt(dx * dx + dy * dy + dz * dz);
            if (length <= 0) return;
            for (var ahead = 16; ahead <= AHEAD; ahead += 16) {
                var bx = (int) Math.floor(x + 0.5 + dx / length * ahead);
                var by = (int) Math.floor(y + 0.5 + dy / length * ahead);
                var bz = (int) Math.floor(z + 0.5 + dz / length * ahead);
                var chunkX = bx >> 4;
                var chunkZ = bz >> 4;
                if (lookup.isLoaded(chunkX, chunkZ)) continue;
                var chunk = ChunkPos.pack(chunkX, chunkZ);
                var sections = lookup.sections(chunk);
                if (sections != null && sections.knows(by >> 4)) continue;
                ask(chunk, by >> 4, LevelSections.key(chunkX, by >> 4, chunkZ));
            }
        }

        @Override
        public void unknownHeights(int x, int z) {
            var chunk = ChunkPos.pack(x >> 4, z >> 4);
            if (missing >= CORRIDOR_LOOKAHEAD || !askedHeights.add(chunk)) return;
            missing++;
            pass.requestHeights(chunk);
        }

        private void ask(long chunk, int sectionY, long key) {
            if (missing >= CORRIDOR_LOOKAHEAD || !asked.add(key)) return;
            missing++;
            pass.request(chunk, sectionY);
        }
    }

    private static final class Walk implements VoxelRay.Visitor {
        private final Pass pass;
        private final Lookup lookup;
        private final LongSet allowed;
        private final LongOpenHashSet asked = new LongOpenHashSet();
        private final double cap;
        private final double lossScale;
        private final double builtScale;
        private final int voxelRadius;
        private final double[] least = RadioMaterial.leastAttenuationTable();
        final double length;

        double loss;
        int missing;

        private long lastChunk = Long.MAX_VALUE;
        private LevelSections.@Nullable ChunkSections lastSections;
        private long lastLive = Long.MAX_VALUE;

        /** Looks for the walls of a tunnel, as the trace will (see {@link TunnelGuide}), so we read their sections too. */
        private final TunnelGuide.Probe probe;

        Walk(Pass pass, double cap, RadioEnvironment env, double[] ray) {
            this.pass = pass;
            lookup = pass.lookup;
            allowed = pass.allowed;
            this.cap = cap;
            var dx = ray[3] - ray[0];
            var dy = ray[4] - ray[1];
            var dz = ray[5] - ray[2];
            probe = new TunnelGuide.Probe(this::probeBlock, TunnelGuide.mainAxis(dx, dy, dz), env);
            length = Math.sqrt(dx * dx + dy * dy + dz * dz);
            var metres = Math.hypot(Math.hypot(dx, dz) * env.metresPerBlock(), dy * env.metresPerBlockVertical());
            lossScale = length <= 0 ? 0 : env.materialLossScale() * metres / length;
            builtScale = env.builtLossScale();
            voxelRadius = env.voxelRadius();
        }

        @Override
        public boolean visit(int x, int y, int z, double enter, double exit) {
            // Out above the ground: what's beyond is outdoors, or a hill, which the trace takes to be rock anyway.
            var ground = lookup.groundHeight(x, z);
            if (ground == TerrainView.UNKNOWN || y >= ground) return enter < MOUNT_CLEARANCE;

            var chunkX = x >> 4;
            var chunkZ = z >> 4;
            BlockRadioInfo info;
            var known = true;
            if (lookup.isLoaded(chunkX, chunkZ)) {
                info = lookup.loadedBlock(x, y, z);
                var key = LevelSections.key(chunkX, y >> 4, chunkZ);
                if (key != lastLive) {
                    lastLive = key;
                    lookup.readLive(ChunkPos.pack(chunkX, chunkZ), y >> 4);
                }
            } else {
                var sectionY = y >> 4;
                var key = LevelSections.key(chunkX, sectionY, chunkZ);
                allowed.add(key);
                var chunk = ChunkPos.pack(chunkX, chunkZ);
                if (chunk != lastChunk) {
                    lastChunk = chunk;
                    lastSections = lookup.sections(chunk);
                }
                var sections = lastSections;
                if (sections != null && sections.knows(sectionY)) {
                    var section = sections.get(sectionY);
                    // One which can't be read is rock to the trace, which only has its heights.
                    info = section == null ? ROCK : section.get(x, y, z);
                } else {
                    if (!ask(chunk, sectionY, key)) return false;
                    // Take it to be open for now, to see what's beyond.
                    info = BlockRadioInfo.AIR;
                    known = false;
                }
            }

            // In a tunnel, the trace looks out for its walls, which may be in other sections.
            if (known && TunnelGuide.Probe.isOpen(info) && probe.isSampled(x, y, z)) {
                probe.measure(x, y, z);
                if (stop) return false;
            }

            var start = Math.max(enter, MOUNT_CLEARANCE);
            if (exit > start && info.fill() > 0) {
                var fill = info.built() ? info.fill() * builtScale : info.fill();
                loss += least[info.material().ordinal()] * fill * lossScale * (exit - start);
            }
            return enter <= voxelRadius || loss <= cap;
        }

        /** Whether we've asked for as many sections as we may. */
        private boolean stop;

        // Ask for a section, if we haven't already. Returns false once we've asked for as many as we may.
        private boolean ask(long chunk, int sectionY, long key) {
            if (!asked.add(key)) return true;
            missing++;
            if (!pass.request(chunk, sectionY) || missing >= LOOKAHEAD) stop = true;
            return !stop;
        }

        // A block the probe looks at: known, or asked for.
        private @Nullable BlockRadioInfo probeBlock(int x, int y, int z) {
            var chunkX = x >> 4;
            var chunkZ = z >> 4;
            if (lookup.isLoaded(chunkX, chunkZ)) return lookup.loadedBlock(x, y, z);

            var sectionY = y >> 4;
            var key = LevelSections.key(chunkX, sectionY, chunkZ);
            allowed.add(key);
            var chunk = ChunkPos.pack(chunkX, chunkZ);
            var sections = lookup.sections(chunk);
            if (sections != null && sections.knows(sectionY)) {
                var section = sections.get(sectionY);
                return section == null ? ROCK : section.get(x, y, z);
            }
            ask(chunk, sectionY, key);
            return null;
        }
    }
}
