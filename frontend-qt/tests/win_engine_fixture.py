"""Load the engine in-process without installing the build's global sitecustomize."""
import ctypes
import os
from unittest import mock

from nspb_qt.win import driver


def load_test_engine(repo):
    if os.name != 'nt':
        return driver.load_upstream(repo)
    # dmsh_mtlcache probes the process library for macOS clonefile. Match the
    # Windows shim's empty library for that probe only, not for any named DLL.
    cdll = ctypes.CDLL

    def win_cdll(name, *args, **kwargs):
        return object() if name is None else cdll(name, *args, **kwargs)

    with mock.patch.object(ctypes, 'CDLL', win_cdll):
        return driver.load_upstream(repo)
