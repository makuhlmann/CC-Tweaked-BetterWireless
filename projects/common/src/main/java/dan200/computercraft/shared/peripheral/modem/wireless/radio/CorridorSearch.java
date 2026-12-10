// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import org.jspecify.annotations.Nullable;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * Looks for a way along tunnels from a radio underground, where the straight way to the other end of its link is
 * blocked: round the tunnels' bends to the other end, or out of a tunnel's mouth. What it finds is a {@link Corridor}.
 * <p>
 * From the radio, and then from each place the way turns, rays are cast in every direction (a fan of 162: every 11.25°
 * round, at five pitches, and straight up and down) through open blocks, until each meets a wall, or comes out above
 * the ground (a mouth). The longest ways on, and those which bring the way nearest the other end, are tried first, as a
 * depth-first search: up to {@link #MAX_BRANCH} from each place, so a branch which ends is backed out of, and no ray
 * which turns back more than {@link #MAX_TURN}. Each new place is checked for a clear view of the other end, or of the
 * open air: that's where the way ends. Then any place whose neighbours see each other is left out, so a straight stretch
 * isn't a zigzag between the fan's directions.
 * <p>
 * The search is bounded by how many blocks it reads ({@link #MAX_READS}), not how far it goes: in a cave every ray runs
 * a long way. It only starts from a tunnel or a room (walls within {@link TunnelGuide#MAX_PROBE} each side along one
 * way, and a floor and a ceiling), not from an open cave. Nothing about it depends on the link's budget, or on which way round the link is traced (it's searched from
 * a fixed end), so its result is the same for every frequency and either direction.
 * <p>
 * The same search runs twice: before the link is traced, to find which sections of unloaded chunks it needs (see
 * {@link MissingSections}), where a block it doesn't know stops it (once the rays from where it is have all been cast),
 * and in the trace, once they're all known.
 */
final class CorridorSearch {
    /** The furthest a ray from a turn is followed, in blocks. */
    static final int MAX_LEG = 96;

    /** The shortest leg worth turning into, in blocks. */
    private static final double MIN_LEG = 3;

    /** The most turns a way may have, before they're thinned out. */
    private static final int MAX_POINTS = 32;

    /** How many places a fan is cast from at most. */
    private static final int MAX_FANS = 48;

    /** How many ways on are tried from each place. */
    static final int MAX_BRANCH = 3;

    /** How many blocks the search may read. */
    static final int MAX_READS = 40_000;

    /** The sharpest a way may turn at once. */
    private static final double MAX_TURN = Math.toRadians(110);

    /** How much of the ray near each antenna is ignored, in blocks: the block it's mounted on. */
    private static final double CLEARANCE = 1.0;

    /** Where the search places a turn, back from the wall the ray met, in blocks. */
    private static final double SETBACK = 0.5;

    /**
     * How far a ray must go out in the open (above the ground) for that to be a tunnel's mouth, in blocks. A skylight or a
     * shaft up to the surface is a block or two across, and the tunnel goes on past it.
     */
    private static final double MOUTH_RUN = 3;

    private static final double[][] FAN = fan();

    /**
     * How the best ways on from a place are nudged, to follow a tunnel which runs between the fan's directions: yaw,
     * then pitch, in radians. A ray 5° off a tunnel 3 wide leaves it after 17 blocks.
     */
    private static final double[][] NUDGES = nudges();

    /** What the search needs to know of the world. */
    interface World extends TunnelGuide.Probe.Blocks {
        /**
         * The ground height of a column (see {@link TerrainView#groundHeight}).
         *
         * @param x The column's X position.
         * @param z The column's Z position.
         * @return The height, or {@link TerrainView#UNKNOWN}.
         */
        int groundHeight(int x, int z);

        /**
         * A block the search met wasn't known. Before the link is traced, this asks for it, and for those further along
         * the ray which met it.
         *
         * @param x  The block's X position.
         * @param y  The block's Y position.
         * @param z  The block's Z position.
         * @param dx Which way the ray was going, along X.
         * @param dy Along Y.
         * @param dz Along Z.
         */
        default void unknown(int x, int y, int z, double dx, double dy, double dz) {
        }

        /**
         * The search needed the ground height of a column, which isn't known ({@link #groundHeight} said
         * {@link TerrainView#UNKNOWN}). Before the link is traced, this asks for it.
         *
         * @param x The column's X position.
         * @param z The column's Z position.
         */
        default void unknownHeights(int x, int z) {
        }
    }

    /** How a search ended. */
    enum Outcome {
        /** There's no way, or the straight way isn't blocked, so there's no need of one. */
        NONE,
        /** A way to the other end along the tunnels. */
        TARGET,
        /** A way out of a tunnel's mouth. */
        MOUTH,
        /** It met blocks it doesn't know. */
        INCOMPLETE,
    }

    /**
     * What a search found.
     *
     * @param outcome  How it ended.
     * @param corridor The way it found, for {@link Outcome#TARGET} and {@link Outcome#MOUTH}.
     */
    record Result(Outcome outcome, @Nullable Corridor corridor) {
        static final Result NONE = new Result(Outcome.NONE, null);
        static final Result INCOMPLETE = new Result(Outcome.INCOMPLETE, null);
    }

    // How a ray stopped.
    private static final int WALL = 0, MOUTH = 1, UNKNOWN = 2, LIMIT = 3, END = 4;

    private final World world;
    private final RadioEnvironment env;
    private final double[] from;
    private final double[] to;

    private int reads;
    /** Whether the search has read as many blocks as it may. */
    private boolean exhausted;
    private boolean incomplete;
    private int fans;
    private final Set<Long> visited = new HashSet<>();

    private CorridorSearch(World world, RadioEnvironment env, double[] from, double[] to) {
        this.world = world;
        this.env = env;
        this.from = from;
        this.to = to;
    }

    /**
     * Look for a way along tunnels between two antennas.
     *
     * @param world What the search knows of the world.
     * @param from  Where the radio underground is: the search starts there.
     * @param to    Where the other end is.
     * @param env   The model parameters.
     * @return What it found.
     */
    static Result find(World world, double[] from, double[] to, RadioEnvironment env) {
        return new CorridorSearch(world, env, from, to).run();
    }

    // A place the way turns at, or ends at, and the wall which turned it there (null at either end).
    private static final class Point {
        final double[] at;
        final @Nullable RadioMaterial wall;

        Point(double[] at, @Nullable RadioMaterial wall) {
            this.at = at;
            this.wall = wall;
        }
    }

    // A way on from a place, as one ray of a fan found it.
    private static final class Candidate {
        final double[] end;
        final double[] direction;
        final double length;
        final double progress;
        final boolean mouth;
        final @Nullable RadioMaterial wall;
        final int index;

        Candidate(double[] end, double[] direction, double length, double progress, boolean mouth, @Nullable RadioMaterial wall, int index) {
            this.end = end;
            this.direction = direction;
            this.length = length;
            this.progress = progress;
            this.mouth = mouth;
            this.wall = wall;
            this.index = index;
        }
    }

    private static final class Frame {
        final Point point;
        final List<Candidate> candidates;
        /** The next candidate to look at, and how many have been tried (those somewhere already been aren't). */
        int next, tried;

        Frame(Point point, List<Candidate> candidates) {
            this.point = point;
            this.candidates = candidates;
        }
    }

    private Result run() {
        // The straight way first: if it's clear (to the other end, or out into the open), the link's direct path is it.
        var straight = cast(from, to, distance(from, to), CLEARANCE, distance(from, to) - CLEARANCE);
        if (straight.stop == UNKNOWN || incomplete) return Result.INCOMPLETE;
        if (straight.stop != WALL) return Result.NONE;

        // Only from a tunnel (or a room): walls each side, along one way or the other, and a floor and a ceiling. In an
        // open cave every ray runs a long way, and there's no tunnel to follow.
        var enclosed = reach(from, 1, -1) >= 0 && reach(from, 1, 1) >= 0
            && ((reach(from, 0, -1) >= 0 && reach(from, 0, 1) >= 0) || (reach(from, 2, -1) >= 0 && reach(from, 2, 1) >= 0));
        if (incomplete) return Result.INCOMPLETE;
        if (!enclosed) return Result.NONE;

        var root = new Frame(new Point(from, null), fan(from, null, CLEARANCE));
        if (incomplete) return Result.INCOMPLETE;
        visited.add(cell(from));

        var frames = new ArrayDeque<Frame>();
        frames.push(root);
        while (!frames.isEmpty()) {
            if (exhausted) return Result.NONE;
            var frame = frames.getFirst();
            if (frame.tried >= MAX_BRANCH || frame.next >= frame.candidates.size()) {
                frames.pop();
                continue;
            }
            var candidate = frame.candidates.get(frame.next++);
            if (candidate.mouth) return finish(frames, null, new Point(candidate.end, null), Outcome.MOUTH);
            if (visited.contains(cell(candidate.end))) continue;
            var end = place(frame.point.at, candidate);
            if (incomplete) return Result.INCOMPLETE;
            visited.add(cell(candidate.end));
            if (!visited.add(cell(end)) && cell(end) != cell(candidate.end)) continue;
            frame.tried++;
            if (frames.size() >= MAX_POINTS) continue;

            // From here, is the other end in view, or the open air?
            var point = new Point(end, candidate.wall);
            var view = cast(end, to, distance(end, to), 0, distance(end, to) - CLEARANCE);
            if (view.stop == UNKNOWN || incomplete) return Result.INCOMPLETE;
            if (view.stop == END) return finish(frames, point, new Point(to, null), Outcome.TARGET);
            if (view.stop == MOUTH) return finish(frames, point, new Point(view.at(end, to), null), Outcome.MOUTH);

            if (fans >= MAX_FANS) return Result.NONE;
            var next = fan(end, candidate.direction, 0);
            if (incomplete) return Result.INCOMPLETE;
            frames.push(new Frame(point, next));
        }
        return Result.NONE;
    }

    // The way through the frames on the stack (the oldest first), then a last place, and its end.
    private Result finish(ArrayDeque<Frame> frames, @Nullable Point last, Point end, Outcome outcome) {
        var points = new ArrayList<Point>(frames.size() + 2);
        var iterator = frames.descendingIterator();
        while (iterator.hasNext()) points.add(iterator.next().point);
        if (last != null) points.add(last);
        points.add(end);

        var thinned = thin(points, outcome);
        if (incomplete) return Result.INCOMPLETE;
        var corridor = build(thinned, outcome);
        if (incomplete) return Result.INCOMPLETE;
        return exhausted ? Result.NONE : new Result(outcome, corridor);
    }

    // Leave out each place whose neighbours see each other, from the start on: from each place kept, keep the last of
    // those after it which it sees, one after another.
    private List<Point> thin(List<Point> points, Outcome outcome) {
        var kept = new ArrayList<Point>(points.size());
        kept.add(points.get(0));
        var i = 0;
        var last = points.size() - 1;
        while (i < last) {
            var j = i + 1;
            while (j < last && sees(points.get(i).at, points.get(j + 1).at, i == 0, j + 1 == last ? outcome : null)) j++;
            if (incomplete) return points;
            kept.add(points.get(j));
            i = j;
        }
        return kept;
    }

    // Whether there's a clear way from one place to another: through open blocks, below the ground but at the mouth.
    private boolean sees(double[] a, double[] b, boolean fromStart, @Nullable Outcome end) {
        var length = distance(a, b);
        var ray = cast(a, b, length, fromStart ? CLEARANCE : 0, end == Outcome.TARGET ? length - CLEARANCE : length);
        if (ray.stop == END || ray.stop == LIMIT) return true;
        // The mouth's in the open air: the ray comes out there.
        return end == Outcome.MOUTH && ray.stop == MOUTH && ray.distance >= length - 1;
    }

    // The way's geometry: how long, what it passes, the tunnels' walls, its turns.
    private Corridor build(List<Point> points, Outcome outcome) {
        var guide = new TunnelGuide();
        var materials = new double[RadioMaterial.COUNT];
        var legs = points.size() - 1;
        var lengths = new double[legs];
        var directions = new double[legs][];
        var total = 0.0;
        var mouthWidth = 2 * env.metresPerBlock();

        for (var leg = 0; leg < legs; leg++) {
            var a = points.get(leg).at;
            var b = points.get(leg + 1).at;
            var blocks = distance(a, b);
            var metres = metres(a, b);
            lengths[leg] = metres;
            total += metres;
            directions[leg] = new double[]{
                (b[0] - a[0]) * env.metresPerBlock() / metres, (b[1] - a[1]) * env.metresPerBlockVertical() / metres,
                (b[2] - a[2]) * env.metresPerBlock() / metres,
            };
            if (blocks <= 0) continue;

            var start = leg == 0 ? CLEARANCE : 0;
            var end = leg == legs - 1 && outcome == Outcome.TARGET ? blocks - CLEARANCE : blocks;
            var probe = new TunnelGuide.Probe(world, TunnelGuide.mainAxis(b[0] - a[0], b[1] - a[1], b[2] - a[2]), env);
            var scale = metres / blocks;
            var lossScale = env.materialLossScale() * scale;
            VoxelRay.traverse(a[0], a[1], a[2], b[0], b[1], b[2], blocks, (x, y, z, enter, exit) -> {
                var inside = Math.max(enter, start);
                var outside = Math.min(exit, end);
                if (outside <= inside) return true;
                reads++;
                var info = world.block(x, y, z);
                if (info == null) {
                    incomplete = true;
                    world.unknown(x, y, z, b[0] - a[0], b[1] - a[1], b[2] - a[2]);
                    return false;
                }
                if (info.fill() > 0) {
                    var fill = info.built() ? info.fill() * env.builtLossScale() : info.fill();
                    materials[info.material().ordinal()] += fill * lossScale * (outside - inside);
                }
                // As the direct path is, where it runs along a tunnel (see PropagationModel#measureTunnel).
                if (TunnelGuide.Probe.isOpen(info) && probe.isSampled(x, y, z)) {
                    var ground = world.groundHeight(x, z);
                    if (ground == TerrainView.UNKNOWN) {
                        incomplete = true;
                        world.unknownHeights(x, z);
                        return false;
                    }
                    if (y < ground && probe.measure(x, y, z)) probe.record(guide, (outside - inside) * scale * TunnelGuide.SPACING);
                }
                return true;
            });
            if (incomplete) return new Corridor(total, materials, guide, new double[0], new RadioMaterial[0], null, 0, 0, null);

            // How wide the tunnel is where the way leaves it.
            if (leg == legs - 1 && outcome == Outcome.MOUTH) {
                var across = TunnelGuide.Probe.isOpen(world.block(floor(a[0]), floor(a[1]), floor(a[2]))) && probe.measure(floor(a[0]), floor(a[1]), floor(a[2]));
                if (across) mouthWidth = probe.across(0) * env.metresPerBlock();
            }
        }

        var turns = new double[3 * Math.max(0, legs - 1)];
        var walls = new RadioMaterial[Math.max(0, legs - 1)];
        for (var i = 0; i < legs - 1; i++) {
            var u = directions[i];
            var v = directions[i + 1];
            var cos = u[0] * v[0] + u[1] * v[1] + u[2] * v[2];
            turns[3 * i] = Math.acos(Math.clamp(cos, -1, 1));
            turns[3 * i + 1] = Math.max(lengths[i], 1);
            turns[3 * i + 2] = Math.max(lengths[i + 1], 1);
            var wall = points.get(i + 1).wall;
            walls[i] = wall == null ? RadioMaterial.ROCK : wall;
        }

        var mouth = outcome == Outcome.MOUTH ? points.get(points.size() - 1).at : null;
        var path = new double[points.size()][];
        for (var i = 0; i < path.length; i++) path[i] = points.get(i).at;
        return new Corridor(
            total, materials, guide, turns, walls, mouth, lengths[legs - 1], mouthWidth, directions[legs - 1]
        ).along(path);
    }

    /**
     * Where a ray stopped.
     *
     * @param stop     How it stopped.
     * @param distance How far along it stopped, in blocks.
     * @param wall     The wall it met, if it did.
     */
    private record Stop(int stop, double distance, @Nullable RadioMaterial wall) {
        double[] at(double[] from, double[] to) {
            var length = CorridorSearch.distance(from, to);
            var t = length <= 0 ? 0 : Math.min(distance + 1e-3, length) / length;
            return new double[]{ from[0] + (to[0] - from[0]) * t, from[1] + (to[1] - from[1]) * t, from[2] + (to[2] - from[2]) * t };
        }
    }

    // Follow a ray from a place towards another, through open blocks: until it meets a wall, comes out above the ground,
    // meets a block we don't know, or gets as far as it may (`limit`: then it stops with END, at the other end).
    private Stop cast(double[] a, double[] b, double length, double ignoreBefore, double limit) {
        var result = new int[]{ LIMIT };
        var where = new double[]{ length };
        var wall = new RadioMaterial[1];
        var dx = b[0] - a[0];
        var dy = b[1] - a[1];
        var dz = b[2] - a[2];
        var end = Math.max(limit, 0);
        // Where the ray came out into the open, if it's still there.
        var open = new double[]{ -1 };
        VoxelRay.traverse(a[0], a[1], a[2], b[0], b[1], b[2], length, (x, y, z, enter, exit) -> {
            if (enter >= end) {
                result[0] = END;
                where[0] = enter;
                return false;
            }
            if (++reads > MAX_READS) {
                exhausted = true;
                return false;
            }
            if (enter < ignoreBefore) return true;

            var ground = world.groundHeight(x, z);
            if (ground == TerrainView.UNKNOWN) {
                result[0] = UNKNOWN;
                where[0] = enter;
                incomplete = true;
                world.unknownHeights(x, z);
                return false;
            }
            if (y >= ground) {
                // Out in the open: a tunnel's mouth, if it stays so (not a skylight, which the tunnel goes on past).
                if (open[0] < 0) open[0] = enter;
                if (exit - open[0] >= MOUTH_RUN) {
                    result[0] = MOUTH;
                    where[0] = open[0];
                    return false;
                }
                return true;
            }
            open[0] = -1;
            var info = world.block(x, y, z);
            if (info == null) {
                result[0] = UNKNOWN;
                where[0] = enter;
                incomplete = true;
                world.unknown(x, y, z, dx, dy, dz);
                return false;
            }
            if (!TunnelGuide.Probe.isOpen(info)) {
                result[0] = WALL;
                where[0] = enter;
                wall[0] = info.material();
                return false;
            }
            return true;
        });
        // A ray which got all the way to its limit without stopping reached the other end, if that's where it was going.
        if (!exhausted && result[0] == LIMIT && end <= length) result[0] = END;
        return new Stop(result[0], where[0], wall[0]);
    }

    // Cast a fan of rays from a place, and the ways on they find, best first.
    private List<Candidate> fan(double[] at, double @Nullable [] heading, double ignoreBefore) {
        fans++;
        var remaining = distance(at, to);
        var candidates = new ArrayList<Candidate>();
        for (var index = 0; index < FAN.length; index++) {
            var direction = FAN[index];
            if (heading != null && angle(heading, direction) > MAX_TURN) continue;

            var candidate = candidate(at, direction, ignoreBefore, remaining, index);
            if (exhausted) break;
            if (candidate != null) candidates.add(candidate);
        }
        // Nearest the other end first, then the longest, then in the fan's order, so the search is the same every time. Of
        // those which end up in the same place, only the first.
        candidates.sort(Comparator.comparingDouble((Candidate c) -> -c.progress).thenComparingDouble(c -> -c.length).thenComparingInt(c -> c.index));
        var places = new HashSet<Long>();
        candidates.removeIf(c -> !c.mouth && !places.add(cell(c.end)));

        // Nudge the best of them, to follow the tunnel as far as it goes.
        for (var i = 0; i < Math.min(MAX_BRANCH, candidates.size()) && !exhausted; i++) {
            var best = candidates.get(i);
            if (best.mouth) continue;
            var yaw = Math.atan2(best.direction[2], best.direction[0]);
            var pitch = Math.asin(Math.clamp(best.direction[1], -1, 1));
            for (var nudge : NUDGES) {
                var p = pitch + nudge[1];
                var direction = new double[]{ Math.cos(p) * Math.cos(yaw + nudge[0]), Math.sin(p), Math.cos(p) * Math.sin(yaw + nudge[0]) };
                if (heading != null && angle(heading, direction) > MAX_TURN) continue;
                var nudged = candidate(at, direction, ignoreBefore, remaining, best.index);
                if (incomplete) return candidates;
                if (nudged != null && !nudged.mouth && nudged.progress > best.progress + 0.5) best = nudged;
            }
            candidates.set(i, best);
        }
        return candidates;
    }

    // Follow one ray of a fan, and the way on it finds, if any.
    private @Nullable Candidate candidate(double[] at, double[] direction, double ignoreBefore, double remaining, int index) {
        var far = new double[]{ at[0] + direction[0] * MAX_LEG, at[1] + direction[1] * MAX_LEG, at[2] + direction[2] * MAX_LEG };
        var ray = cast(at, far, MAX_LEG, ignoreBefore, MAX_LEG + 1);
        if (ray.stop == UNKNOWN || exhausted) return null;

        var mouth = ray.stop == MOUTH;
        var length = mouth ? ray.distance + 1e-3 : ray.distance - SETBACK;
        if (length < (mouth ? SETBACK : MIN_LEG)) return null;
        var end = new double[]{ at[0] + direction[0] * length, at[1] + direction[1] * length, at[2] + direction[2] * length };
        return new Candidate(end, direction, length, remaining - distance(end, to), mouth, ray.wall, index);
    }

    private static double[][] nudges() {
        var step = Math.PI / 16 / 4;
        return new double[][]{
            { step, 0 }, { -step, 0 }, { 2 * step, 0 }, { -2 * step, 0 }, { 3 * step, 0 }, { -3 * step, 0 },
            { 0, Math.toRadians(5) }, { 0, Math.toRadians(-5) }, { 0, Math.toRadians(10) }, { 0, Math.toRadians(-10) },
        };
    }

    // Where to turn, along a way on from a place: in the middle of the tunnel, across the way, near where the ray met the
    // wall, but in view of the place. Places by the wall make the way zigzag, and hide what's straight ahead. Where the
    // middle by the wall is out of view (round the inside of a bend), a little further back.
    private double[] place(double[] from, Candidate candidate) {
        var direction = candidate.direction;
        for (var fraction : new double[]{ 1, 0.75, 0.5 }) {
            var length = candidate.length * fraction;
            if (fraction < 1 && length < MIN_LEG) break;
            var at = new double[]{ from[0] + direction[0] * length, from[1] + direction[1] * length, from[2] + direction[2] * length };
            var centred = centre(from, at, direction);
            if (incomplete) return candidate.end;
            if (centred != null) return centred;
        }
        return candidate.end;
    }

    // Move a place to the middle of the tunnel, across the way it was reached: halfway between the walls each way along
    // the two axes the way runs least along. Null if that's out of view of where it was reached from.
    private double @Nullable [] centre(double[] from, double[] at, double[] direction) {
        var main = TunnelGuide.mainAxis(direction[0], direction[1], direction[2]);
        var centred = at.clone();
        for (var axis = 0; axis < 3; axis++) {
            if (axis == main) continue;
            var low = reach(at, axis, -1);
            var high = reach(at, axis, 1);
            if (low < 0 || high < 0) continue;
            centred[axis] = Math.floor(at[axis]) + (high - low + 1) / 2.0;
        }
        if (incomplete) return null;
        var length = distance(from, centred);
        var ray = cast(from, centred, length, 0, length);
        return ray.stop == END || ray.stop == LIMIT ? centred : null;
    }

    // How many open blocks there are from a place's block (not counting it) to a wall, one way along an axis, or -1 if
    // there's no wall in reach (TunnelGuide#MAX_PROBE), or we don't know.
    private int reach(double[] at, int axis, int step) {
        var x = floor(at[0]);
        var y = floor(at[1]);
        var z = floor(at[2]);
        for (var distance = 1; distance <= TunnelGuide.MAX_PROBE + 1; distance++) {
            var bx = axis == 0 ? x + step * distance : x;
            var by = axis == 1 ? y + step * distance : y;
            var bz = axis == 2 ? z + step * distance : z;
            reads++;
            var info = world.block(bx, by, bz);
            if (info == null) {
                incomplete = true;
                world.unknown(bx, by, bz, axis == 0 ? step : 0, axis == 1 ? step : 0, axis == 2 ? step : 0);
                return -1;
            }
            if (!TunnelGuide.Probe.isOpen(info)) return distance - 1;
        }
        return -1;
    }

    private static double[][] fan() {
        var directions = new ArrayList<double[]>();
        for (var pitch : new double[]{ 0, 20, -20, 45, -45 }) {
            var p = Math.toRadians(pitch);
            for (var step = 0; step < 32; step++) {
                var yaw = step * Math.PI / 16;
                directions.add(new double[]{ Math.cos(p) * Math.cos(yaw), Math.sin(p), Math.cos(p) * Math.sin(yaw) });
            }
        }
        directions.add(new double[]{ 0, 1, 0 });
        directions.add(new double[]{ 0, -1, 0 });
        return directions.toArray(new double[0][]);
    }

    // Which 4-block cell a place is in, to tell where the search has been.
    private static long cell(double[] at) {
        var x = (long) Math.floorDiv(floor(at[0]), 4) & 0x1FFFFF;
        var y = (long) Math.floorDiv(floor(at[1]), 4) & 0x1FFFFF;
        var z = (long) Math.floorDiv(floor(at[2]), 4) & 0x1FFFFF;
        return (x << 42) | (y << 21) | z;
    }

    private static int floor(double value) {
        return (int) Math.floor(value);
    }

    private static double angle(double[] u, double[] v) {
        return Math.acos(Math.clamp(u[0] * v[0] + u[1] * v[1] + u[2] * v[2], -1, 1));
    }

    static double distance(double[] a, double[] b) {
        var dx = b[0] - a[0];
        var dy = b[1] - a[1];
        var dz = b[2] - a[2];
        return Math.sqrt(dx * dx + dy * dy + dz * dz);
    }

    private double metres(double[] a, double[] b) {
        return Math.hypot(Math.hypot(b[0] - a[0], b[2] - a[2]) * env.metresPerBlock(), (b[1] - a[1]) * env.metresPerBlockVertical());
    }
}
