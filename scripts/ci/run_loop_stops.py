"""Prints who calls CFRunLoopStop while a test process runs under LLDB (#151).

trace-run-loop-stops.sh loads this into LLDB. Each call is let through without stopping the
process. The calls that matter are the ones that end the test runner's own run of the main loop:
the innermost loop on the main thread's stack is then one that CFRunLoopRun() started. All others
only end a nested wait, which is what those callers mean to do.
"""

from __future__ import annotations

import collections

MAXIMUM_FRAMES = 45
stacks: collections.Counter[tuple[bool, tuple[str, ...]]] = collections.Counter()


def names(thread, limit: int) -> list[str]:
    return [
        f"{frame.GetModule().GetFileSpec().GetFilename()}  {frame.GetFunctionName()}"
        for frame in (thread.GetFrameAtIndex(i) for i in range(min(limit, thread.GetNumFrames())))
    ]


def ends_the_runners_loop(functions: list[str]) -> bool:
    """`functions` is the main thread's stack, innermost first."""
    for index, name in enumerate(functions):
        if name == "__CFRunLoopRun":
            outside = functions[index + 1 : index + 5]
            for caller in outside:
                if "RunSpecific" not in caller:
                    return caller == "CFRunLoopRun"
            return False
    return False


def called(frame, _location, _arguments, _dictionary) -> bool:
    thread = frame.GetThread()
    main = thread.GetProcess().GetThreadAtIndex(0)
    depth = main.GetNumFrames()
    ends = ends_the_runners_loop(
        [main.GetFrameAtIndex(i).GetFunctionName() or "" for i in range(depth)]
    )
    stack = names(thread, MAXIMUM_FRAMES)
    key = (ends, tuple(stack))
    stacks[key] += 1
    where = "main thread" if thread.GetIndexID() == main.GetIndexID() else "another thread"
    print(
        f"RUNLOOP stop {sum(stacks.values())} from the {where}, "
        + ("ENDS THE RUNNER'S LOOP" if ends else "nested wait only"),
        flush=True,
    )
    if stacks[key] == 1:
        for name in stack:
            print(f"RUNLOOP     {name}", flush=True)
    return False


def summary(_debugger, _command, result, _dictionary) -> None:
    result.AppendMessage(
        f"RUNLOOP summary: {sum(stacks.values())} stops, {len(stacks)} different stacks"
    )
    for (ends, stack), count in sorted(stacks.items(), key=lambda item: (-item[0][0], -item[1])):
        result.AppendMessage(
            f"RUNLOOP {count} x " + ("ENDS THE RUNNER'S LOOP" if ends else "nested wait only")
        )
        for name in stack if ends else stack[:6]:
            result.AppendMessage(f"RUNLOOP     {name}")


def __lldb_init_module(debugger, _dictionary) -> None:
    debugger.HandleCommand(
        f"command script add --overwrite --function {__name__}.summary run-loop-stops"
    )
