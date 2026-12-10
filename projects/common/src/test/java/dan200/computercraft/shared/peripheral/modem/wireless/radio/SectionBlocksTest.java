// SPDX-FileCopyrightText: 2026 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.shared.peripheral.modem.wireless.radio;

import com.mojang.serialization.Codec;
import dan200.computercraft.test.shared.WithMinecraft;
import it.unimi.dsi.fastutil.ints.IntOpenHashSet;
import net.minecraft.SharedConstants;
import net.minecraft.nbt.CompoundTag;
import net.minecraft.nbt.ListTag;
import net.minecraft.nbt.NbtOps;
import net.minecraft.nbt.StringTag;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.PalettedContainer;
import net.minecraft.world.level.chunk.Strategy;
import org.junit.jupiter.api.Test;

import java.util.function.Function;

import static org.junit.jupiter.api.Assertions.*;

@WithMinecraft
class SectionBlocksTest {
    private static final BlockRadioInfo ROCK = BlockRadioInfo.full(RadioMaterial.ROCK);
    private static final BlockRadioInfo GLASS = BlockRadioInfo.built(RadioMaterial.GLASS);

    private static final Function<BlockState, BlockRadioInfo> MAPPING = SectionBlocksTest::mapping;

    // Block tags don't work under the test bootstrap, so say what each block is here.
    private static BlockRadioInfo mapping(BlockState state) {
        if (state.isAir()) return BlockRadioInfo.AIR;
        if (state.is(Blocks.GLASS)) return GLASS;
        return ROCK;
    }

    private static Strategy<BlockState> strategy() {
        return Strategy.createForBlockStates(Block.BLOCK_STATE_REGISTRY);
    }

    private static PalettedContainer<BlockState> stone() {
        return new PalettedContainer<>(Blocks.STONE.defaultBlockState(), strategy());
    }

    // Stone with a tunnel through it along X, 3 wide and 3 tall, with a glass window in its wall.
    private static PalettedContainer<BlockState> tunnel() {
        var states = stone();
        for (var x = 0; x < 16; x++) {
            for (var y = 4; y < 7; y++) {
                for (var z = 6; z < 9; z++) states.set(x, y, z, Blocks.AIR.defaultBlockState());
            }
        }
        states.set(3, 5, 9, Blocks.GLASS.defaultBlockState());
        states.set(4, 2, 2, Blocks.COAL_ORE.defaultBlockState());
        return states;
    }

    @Test
    void readsEachBlock() {
        var blocks = SectionBlocks.of(tunnel(), MAPPING);
        assertFalse(blocks.isUniform());
        assertEquals(BlockRadioInfo.AIR, blocks.get(0, 5, 7));
        assertEquals(BlockRadioInfo.AIR, blocks.get(15, 4, 6));
        assertEquals(ROCK, blocks.get(0, 3, 7), "Floor");
        assertEquals(ROCK, blocks.get(0, 7, 7), "Ceiling");
        assertEquals(GLASS, blocks.get(3, 5, 9));
        assertEquals(ROCK, blocks.get(4, 2, 2), "Ore is rock");
        // Only the position within the section matters.
        assertEquals(BlockRadioInfo.AIR, blocks.get(16 * 5, 16 * -3 + 5, 16 * 7 + 7));
        // Three kinds of block need two bits a block.
        assertTrue(blocks.bytes() <= 1200, "Too big: " + blocks.bytes());
    }

    @Test
    void oneMaterialThroughoutStoresNothing() {
        var states = stone();
        states.set(1, 2, 3, Blocks.COAL_ORE.defaultBlockState());
        states.set(4, 5, 6, Blocks.IRON_ORE.defaultBlockState());
        var blocks = SectionBlocks.of(states, MAPPING);
        assertTrue(blocks.isUniform());
        assertEquals(ROCK, blocks.get(1, 2, 3));
        assertEquals(ROCK, blocks.get(9, 9, 9));
    }

    @Test
    void anEmptySectionIsAir() {
        var blocks = SectionBlocks.of(new PalettedContainer<>(Blocks.AIR.defaultBlockState(), strategy()), MAPPING);
        assertSame(SectionBlocks.AIR, blocks);
    }

    @Test
    void decodesSectionsFromAChunk() {
        var codec = PalettedContainer.codecRW(BlockState.CODEC, strategy(), Blocks.AIR.defaultBlockState());
        var chunk = chunk(codec, "minecraft:full", SharedConstants.getCurrentVersion().dataVersion().version());

        var ys = new IntOpenHashSet(new int[]{ 2, 3, 4, 7 });
        var sections = LevelSections.decode(chunk, codec, ys, MAPPING);
        assertNotNull(sections);
        assertEquals(4, sections.size());

        var two = sections.get(2);
        assertNotNull(two);
        assertEquals(BlockRadioInfo.AIR, two.get(0, 5, 7), "The tunnel");
        assertEquals(GLASS, two.get(3, 5, 9));
        var three = sections.get(3);
        assertNotNull(three);
        assertEquals(ROCK, three.get(0, 0, 0));
        assertNull(sections.get(4), "A section which doesn't parse can't be read");
        assertTrue(sections.containsKey(4));
        assertSame(SectionBlocks.AIR, sections.get(7), "Chunks don't save empty sections");
    }

    @Test
    void readsOnlyFinishedChunksOfThisVersionOrBefore() {
        var codec = PalettedContainer.codecRW(BlockState.CODEC, strategy(), Blocks.AIR.defaultBlockState());
        var version = SharedConstants.getCurrentVersion().dataVersion().version();
        var ys = new IntOpenHashSet(new int[]{ 2 });
        assertNull(LevelSections.decode(chunk(codec, "minecraft:features", version), codec, ys, MAPPING));
        assertNull(LevelSections.decode(chunk(codec, "minecraft:full", version + 1), codec, ys, MAPPING));
        assertNotNull(LevelSections.decode(chunk(codec, "minecraft:full", version - 100), codec, ys, MAPPING));
    }

    private static CompoundTag chunk(Codec<PalettedContainer<BlockState>> codec, String status, int version) {
        var sections = new ListTag();
        sections.add(section(2, codec.encodeStart(NbtOps.INSTANCE, tunnel()).getOrThrow()));
        sections.add(section(3, codec.encodeStart(NbtOps.INSTANCE, stone()).getOrThrow()));

        var broken = new CompoundTag();
        var palette = new ListTag();
        palette.add(StringTag.valueOf("computercraft:no_such_block"));
        palette.add(StringTag.valueOf("minecraft:stone"));
        broken.put("palette", palette);
        broken.putLongArray("data", new long[256]);
        sections.add(section(4, broken));

        var chunk = new CompoundTag();
        chunk.putString("Status", status);
        chunk.putInt("DataVersion", version);
        chunk.put("sections", sections);
        return chunk;
    }

    private static CompoundTag section(int y, net.minecraft.nbt.Tag states) {
        var section = new CompoundTag();
        section.putByte("Y", (byte) y);
        section.put("block_states", states);
        return section;
    }
}
