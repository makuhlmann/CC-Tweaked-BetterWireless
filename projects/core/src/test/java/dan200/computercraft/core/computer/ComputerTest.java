// SPDX-FileCopyrightText: 2019 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.core.computer;

import com.google.common.io.CharStreams;
import dan200.computercraft.api.lua.ILuaAPI;
import dan200.computercraft.api.lua.ILuaContext;
import dan200.computercraft.api.lua.LuaException;
import dan200.computercraft.api.lua.LuaFunction;
import org.junit.jupiter.api.Assertions;
import org.junit.jupiter.api.Test;

import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.locks.LockSupport;

import static java.time.Duration.ofSeconds;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;

public class ComputerTest {
    @Test
    public void testTimeout() {
        assertTimeoutPreemptively(ofSeconds(20), () -> {
            try {
                ComputerBootstrap.run("print('Hello') while true do end", ComputerBootstrap.MAX_TIME);
            } catch (AssertionError e) {
                if (e.getMessage().equals("/test.lua:1: Too long without yielding")) return;
                throw e;
            }

            Assertions.fail("Expected computer to timeout");
        });
    }

    @Test
    public void testDuplicateObjects() {
        class CustomApi implements ILuaAPI {
            @Override
            public String[] getNames() {
                return new String[]{ "custom" };
            }

            @LuaFunction
            public final Object[] getObjects() {
                return new Object[]{ List.of(), List.of() };
            }
        }

        ComputerBootstrap.run("""
            local x, y = custom.getObjects()
            assert(x ~= y)
            """, i -> i.addApi(new CustomApi()), 50);
    }

    /**
     * Fills a computer's event queue, while holding up the computer itself.
     */
    public static final class FloodApi implements ILuaAPI {
        private final Computer computer;
        private final AtomicInteger ticks = new AtomicInteger();

        private FloodApi(Computer computer) {
            this.computer = computer;
        }

        @Override
        public String[] getNames() {
            return new String[]{ "flood" };
        }

        @Override
        public void update() {
            ticks.incrementAndGet();
        }

        /**
         * Queue 1000 events, start a task on the main thread, and then keep the computer busy until the task has
         * finished (and any short timer has gone off).
         *
         * @param context The context to start the task with.
         * @return The task's id.
         * @throws LuaException If the task cannot be started.
         */
        @LuaFunction
        public long fill(ILuaContext context) throws LuaException {
            for (var i = 0; i < 1000; i++) computer.queueEvent("junk", null);
            var task = context.issueMainThreadTask(() -> null);
            hold();
            return task;
        }

        /**
         * Keep the computer busy for a few ticks.
         */
        @LuaFunction
        public void hold() {
            var until = ticks.get() + 4;
            while (ticks.get() < until) LockSupport.parkNanos(TimeUnit.MILLISECONDS.toNanos(5));
        }
    }

    /**
     * A flood of events doesn't stop programs from receiving their timers and the results of their tasks, without which
     * they'd wait forever.
     */
    @Test
    public void testTimersAndTasksArriveWithFullQueue() {
        ComputerBootstrap.run("""
            local timer = os.startTimer(0.05)
            local task = flood.fill()

            local got_timer, got_task, junk = false, false, 0
            while not got_timer or not got_task do
                local event, id = os.pullEvent()
                if event == "timer" and id == timer then got_timer = true
                elseif event == "task_complete" and id == task then got_task = true
                elseif event == "junk" then junk = junk + 1
                end
            end

            assertion.assert(junk > 0 and junk <= 256, "Received " .. junk .. " events")
            """, i -> i.addApi(new FloodApi(i)), 10);
    }

    /**
     * A program which starts timers without waiting for them can't use up all memory.
     */
    @Test
    public void testWaitingTimersAreLimited() {
        ComputerBootstrap.run("""
            for _ = 1, 20000 do os.startTimer(0.05) end
            flood.hold()

            local timers = 0
            for _ = 1, 8000 do
                if os.pullEvent() == "timer" then timers = timers + 1 end
            end

            local last = os.startTimer(0.2)
            while true do
                local event, id = os.pullEvent("timer")
                if id == last then break end
                timers = timers + 1
            end

            assertion.assert(timers > 7000 and timers <= 8192, "Received " .. timers .. " timers")
            """, i -> i.addApi(new FloodApi(i)), 10);
    }

    /**
     * Programs can't get past the limit by naming their own events like a timer's.
     */
    @Test
    public void testProgramsCannotAvoidEventLimit() {
        ComputerBootstrap.run("""
            for _ = 1, 1000 do os.queueEvent("timer", "mine") end

            local last, mine = os.startTimer(0.2), 0
            while true do
                local _, id = os.pullEvent("timer")
                if id == last then break end
                if id == "mine" then mine = mine + 1 end
            end

            assertion.assert(mine > 0 and mine <= 256, "Received " .. mine .. " events")
            """, 10);
    }

    public static void main(String[] args) throws Exception {
        var stream = ComputerTest.class.getClassLoader().getResourceAsStream("benchmark.lua");
        try (var reader = new InputStreamReader(Objects.requireNonNull(stream), StandardCharsets.UTF_8)) {
            var contents = CharStreams.toString(reader);
            ComputerBootstrap.run(contents, 1000);
        }
    }
}
