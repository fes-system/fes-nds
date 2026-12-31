# SPDX-License-Identifier: GPL-3.0-or-later
"""The DS board answers every question the shared machine producer asks a board."""
import inspect
import re
import unittest

from boards.de25nano.nds import build
from boards.de25nano.producers import build_machine_package


class NdsBoardTests(unittest.TestCase):
    def test_producer_hooks(self):
        # The producer keeps spec.board in a local named board while it builds.
        hooks = set(re.findall(r"\bboard\.([a-z_]+)\(", inspect.getsource(build_machine_package.Machine)))
        self.assertIn("compile_board", hooks)
        self.assertEqual([name for name in sorted(hooks) if not callable(getattr(build.board, name, None))], [])
        self.assertFalse(build.board.has_coherent_arena(build))


if __name__ == "__main__":
    unittest.main()
