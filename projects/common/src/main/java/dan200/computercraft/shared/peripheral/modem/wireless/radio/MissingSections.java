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
    }

    /** Each enclosed radio and the other end: {@code x, y, z} of each. */
    private final List<double[]> rays;
    private LongSet allowed = LongSets.EMPTY_SET;

    private MissingSections(List<double[]> rays) {
        this.rays = rays;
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
        if (isEnclosed(terrain, a)) rays.add(new double[]{ a[0], a[1], a[2], b[0], b[1], b[2] });
        if (isEnclosed(terrain, b)) rays.add(new double[]{ b[0], b[1], b[2], a[0], a[1], a[2] });
        return rays.isEmpty() ? null : new MissingSections(rays);
    }

    /**
     * Whether an antenna is below the ground of its column: under a roof, or underground.
     *
     * @param terrain The terrain.
     * @param antenna The antenna's position.
     * @return Whether it is.
     */
    static boolean isEnclosed(TerrainView terrain, double[] antenna) {
        var ground = terrain.groundHeight((int) Math.floor(antenna[0]), (int) Math.floor(antenna[2]));
        return ground != TerrainView.UNKNOWN && Math.floor(antenna[1]) < ground;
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
        var allowed = new LongOpenHashSet();
        var complete = true;
        for (var ray : rays) {
            var walk = new Walk(lookup, allowed, cap, env, ray);
            VoxelRay.traverse(ray[0], ray[1], ray[2], ray[3], ray[4], ray[5], walk.length, walk);
            if (walk.missing > 0) complete = false;
        }
        this.allowed = allowed;
        return complete;
    }

    private static final class Walk implements VoxelRay.Visitor {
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

        Walk(Lookup lookup, LongSet allowed, double cap, RadioEnvironment env, double[] ray) {
            this.lookup = lookup;
            this.allowed = allowed;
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
            if (!lookup.request(chunk, sectionY) || missing >= LOOKAHEAD) stop = true;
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
