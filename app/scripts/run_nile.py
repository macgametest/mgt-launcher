"""Starts nile (Amazon Games) from Resources/nile with the bundled Python: python3 -I run_nile.py <nile arguments>."""
import os
import sys

sys.dont_write_bytecode = True
here = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [here, os.path.join(here, "site-packages")]

from nile.cli import main  # noqa: E402

sys.exit(main())
