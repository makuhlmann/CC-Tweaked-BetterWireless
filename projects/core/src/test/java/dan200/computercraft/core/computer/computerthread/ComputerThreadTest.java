// SPDX-FileCopyrightText: 2022 The CC: Tweaked Developers
//
// SPDX-License-Identifier: MPL-2.0

package dan200.computercraft.core.computer.computerthread;

import dan200.computercraft.core.computer.TimeoutState;
import dan200.computercraft.test.core.ConcurrentHelpers;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.Timeout;
import org.junit.jupiter.api.parallel.Execution;
import org.junit.jupiter.api.parallel.ExecutionMode;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.util.ArrayList;
import java.util.Locale;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

import static org.hamcrest.MatcherAssert.assertThat;
import static org.hamcrest.Matchers.closeTo;
import static org.hamcrest.Matchers.lessThanOrEqualTo;
import static org.junit.jupiter.api.Assertions.*;

@Timeout(value = 15)
@Execution(ExecutionMode.CONCURRENT)
public class ComputerThreadTest {
    private static final Logger LOG = LoggerFactory.getLogger(ComputerThreadTest.class);
    private ComputerThreadRunner manager;

    @BeforeEach
    public void before() {
        manager = new ComputerThreadRunner();
    }

    @AfterEach
    public void after() {
        manager.close();
    }

    /**
     * Computers run before the threads which generate terrain, but don't get in the way of the server thread.
     */
    @Test
    public void testWorkerPriority() throws Exception {
        var computer = manager.createWorker((executor, timeout) ->
            assertEquals(ComputerThread.WORKER_PRIORITY, Thread.currentThread().getPriority()));

        manager.startAndWait(computer);
    }

    @Test
    public void testSoftAbort() throws Exception {
        var computer = manager.createWorker((executor, timeout) -> {
            executor.setRemainingTime(TimeoutState.TIMEOUT);
            assertFalse(timeout.isSoftAborted(), "Should not start soft-aborted");

            var delay = ConcurrentHelpers.waitUntil(timeout::isSoftAborted);
            assertThat("Should be soft aborted", delay * 1e-9, closeTo(7, 1.0));
            LOG.info("Slept for {}", delay);
        });

        manager.startAndWait(computer);
    }

    @Test
    public void testHardAbort() throws Exception {
        var computer = manager.createWorker((executor, timeout) -> {
            executor.setRemainingTime(TimeoutState.TIMEOUT);
            assertFalse(timeout.isHardAborted(), "Should not start soft-aborted");

            assertThrows(InterruptedException.class, () -> Thread.sleep(11_000), "Sleep should be hard aborted");
            assertTrue(timeout.isHardAborted(), "Thread should be hard aborted");
        });

        manager.startAndWait(computer);
    }

    /**
     * A computer whose disk stalls (a backup running, say) isn't killed for it: of a wait on the disk, only the
     * allowance counts towards the timeout.
     *
     * @throws Exception If the computer fails.
     */
    @Test
    public void testWaitOnDiskDoesNotTimeOut() throws Exception {
        var computer = manager.createWorker((executor, timeout) -> {
            executor.setRemainingTime(TimeUnit.MILLISECONDS.toNanos(500));

            // Counted, this would be soft aborted after 0.5 s, and interrupted after 3.5 s.
            timeout.startBlocking();
            assertDoesNotThrow(() -> Thread.sleep(4_000), "A wait on the disk should not be interrupted");
            timeout.stopBlocking();
            assertFalse(timeout.isSoftAborted(), "A wait on the disk should not count towards the timeout");

            // Running on, the time left (less the allowance) still runs out.
            var delay = ConcurrentHelpers.waitUntil(timeout::isSoftAborted);
            assertThat("Soft aborted once the time left is used", delay * 1e-9, closeTo(0.45, 0.25));
        });

        manager.startAndWait(computer);
    }

    @Test
    public void testNoPauseIfNoOtherMachines() throws Exception {
        var computer = manager.createWorker((executor, timeout) -> {
            var didPause = ConcurrentHelpers.waitUntil(timeout::isPaused, 5, TimeUnit.SECONDS);
            assertFalse(didPause, "Machine shouldn't have paused within 5s");
        });

        manager.startAndWait(computer);
    }

    @Test
    public void testPauseIfSomeOtherMachine() throws Exception {
        var computer = manager.createWorker((executor, timeout) -> {
            var budget = manager.thread().scaledPeriod();
            assertEquals(budget, TimeUnit.MILLISECONDS.toNanos(25), "Budget should be 25ms");

            var delay = ConcurrentHelpers.waitUntil(timeout::isPaused);
            // Linux appears to have much more accurate timing than Windows/OSX. Or at least on CI!
            var time = System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("linux") ? 0.05 : 0.3;
            assertThat("Paused within a short time", delay * 1e-9, lessThanOrEqualTo(time));
        });

        manager.createLoopingComputer();

        manager.startAndWait(computer);
    }

    /**
     * The server thread submits computers, and so should not wait for a worker which has the lock, but isn't getting any
     * processor time.
     *
     * @throws Exception If the computer fails.
     */
    @Test
    public void testSubmitDoesNotWaitForLock() throws Exception {
        // Ensure the worker and monitor are running.
        manager.startAndWait(manager.createWorker((executor, timeout) -> {
        }));

        var executed = new CountDownLatch(2);
        var first = manager.createWorker((executor, timeout) -> executed.countDown());
        var second = manager.createWorker((executor, timeout) -> executed.countDown());

        var submitter = new Thread(() -> {
            first.executor().submit();
            second.executor().submit();
        });

        manager.thread().computerLock.lock();
        try {
            submitter.start();
            submitter.join(TimeUnit.SECONDS.toMillis(5));
            assertFalse(submitter.isAlive(), "Submitting a computer should not wait for the lock");
            assertTrue(manager.thread().hasPendingWork(), "Submitted computers should count as pending work");
        } finally {
            manager.thread().computerLock.unlock();
        }

        assertTrue(executed.await(5, TimeUnit.SECONDS), "Computers should run once the lock is released");
    }

    /**
     * Submit computers from many threads at once, and check each computer runs after it was last submitted.
     *
     * @throws Exception If the computer fails.
     */
    @Test
    public void testSubmitFromManyThreads() throws Exception {
        final int computerCount = 16, submitterCount = 4, submissions = 50_000;

        try (var runner = new ComputerThreadRunner(4)) {
            var requested = new AtomicLong[computerCount];
            var handled = new AtomicLong[computerCount];
            var computers = new ComputerThreadRunner.Worker[computerCount];
            for (var i = 0; i < computerCount; i++) {
                var request = requested[i] = new AtomicLong();
                var handle = handled[i] = new AtomicLong();
                computers[i] = runner.createWorker((executor, timeout) -> handle.set(request.get()));
            }

            var submitters = new ArrayList<Thread>();
            for (var i = 0; i < submitterCount; i++) {
                var offset = i;
                var submitter = new Thread(() -> {
                    for (var j = 0; j < submissions; j++) {
                        var computer = (offset + j) % computerCount;
                        requested[computer].incrementAndGet();
                        computers[computer].executor().submit();
                    }
                });
                submitters.add(submitter);
                submitter.start();
            }
            for (var submitter : submitters) submitter.join();

            for (var i = 0; i < computerCount; i++) {
                var computer = i;
                assertTrue(
                    ConcurrentHelpers.waitUntil(() -> handled[computer].get() == requested[computer].get(), 5, TimeUnit.SECONDS),
                    "Computer " + i + " should run after it was last submitted"
                );
            }
        }
    }
}
