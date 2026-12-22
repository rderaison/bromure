import importlib.util
import os

SETUP = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                     "../../Sources/AgentCoding/Resources/vm-setup")


def load(name):
    """A guest script as a fresh module (each test patches its own)."""
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(SETUP, name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m
