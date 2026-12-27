"""Prints who calls CFRunLoopStop while a test process runs under LLDB (#151).

trace-run-loop-stops.sh loads this into LLDB. Each call is let through without stopping the
process. The calls that matter are the ones that end the test runner's own run of the main loop:
the innermost loop on the main thread's stack is then one that CFRunLoopRun() started. All others
only end a nested wait, which is what those callers mean to do.

The stops come from blocks that somebody queued with CFRunLoopPerformBlock, and by the time such a
block runs its caller is gone from the stack. So the queueing is watched as well: a block whose
code calls CFRunLoopStop is reported with the stack of whoever queued it.
"""

from __future__ import annotations

import collections

MAXIMUM_FRAMES = 45
stacks: collections.Counter[tuple[bool, tuple[str, ...]]] = collections.Counter()

# A block holds the address of its code 16 bytes in. The upper bits may carry a signature.
BLOCK_CODE_OFFSET = 16
ADDRESS_BITS = (1 << 47) - 1
BLOCK_INSTRUCTIONS = 60
block_codes: dict[int, tuple[str, bool]] = {}
queued: collections.Counter[tuple[str, tuple[str, ...]]] = collections.Counter()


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


def calls_stop(instructions: list[tuple[str, str]]) -> bool:
    """`instructions` is a block's own code, each as its name and what LLDB says it refers to."""
    for name, refers_to in instructions:
        if "CFRunLoopStop" in refers_to:
            return True
        if name.startswith("ret"):
            return False
    return False


def block_code(target, address: int) -> tuple[str, bool]:
    """The name of the block's code and whether it calls CFRunLoopStop."""
    if address not in block_codes:
        import lldb

        place = lldb.SBAddress(address, target)
        code = target.ReadInstructions(place, BLOCK_INSTRUCTIONS)
        stops = calls_stop(
            [(one.GetMnemonic(target) or "", one.GetComment(target) or "") for one in code]
        )
        module = place.GetModule().GetFileSpec().GetFilename()
        name = f"{module}  {place.GetSymbol().GetName() or hex(address)}"
        block_codes[address] = (name, stops)
        print(f"RUNLOOP block {name}" + ("  CALLS CFRunLoopStop" if stops else ""), flush=True)
    return block_codes[address]


def block_queued(frame, _location, _arguments, _dictionary) -> bool:
    import lldb

    process = frame.GetThread().GetProcess()
    error = lldb.SBError()
    # The third argument; CI Macs are Apple silicon.
    block = frame.FindRegister("x2").GetValueAsUnsigned()
    code = process.ReadPointerFromMemory(block + BLOCK_CODE_OFFSET, error)
    if error.Fail():
        print(f"RUNLOOP block at {block:#x} could not be read: {error}", flush=True)
        return False
    name, stops = block_code(process.GetTarget(), code & ADDRESS_BITS)
    if stops:
        queued[(name, tuple(names(frame.GetThread(), MAXIMUM_FRAMES)))] += 1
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
    result.AppendMessage(f"RUNLOOP summary: {len(block_codes)} kinds of block were queued")
    for (block, stack), count in queued.most_common():
        result.AppendMessage(f"RUNLOOP {count} x a block that stops the loop, {block}, queued by")
        for name in stack:
            result.AppendMessage(f"RUNLOOP     {name}")


def __lldb_init_module(debugger, _dictionary) -> None:
    debugger.HandleCommand(
        f"command script add --overwrite --function {__name__}.summary run-loop-stops"
    )
