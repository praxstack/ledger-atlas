from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/ci"))

from run_loop_stops import ends_the_runners_loop

RUNNER = ["__CFRunLoopRun", "_CFRunLoopRunSpecificWithOptions", "CFRunLoopRun", "main"]


def test_a_stop_ends_the_runners_loop_only_when_no_other_loop_runs_inside_it() -> None:
    nested = ["CFRunLoopStop", "__CFRunLoopRun", "CFRunLoopRunSpecific", "CFRunLoopRunInMode"]
    assert ends_the_runners_loop(["CFRunLoopStop", "QuitEventLoop", *RUNNER])
    assert not ends_the_runners_loop([*nested, "-[NSRunLoop runMode:beforeDate:]", *RUNNER])
    # A restarted loop runs inside the first one and is the runner's own as well.
    assert ends_the_runners_loop(["CFRunLoopStop", *RUNNER[:3], "observer", *RUNNER])
    assert not ends_the_runners_loop(["CFRunLoopStop", "main"])
