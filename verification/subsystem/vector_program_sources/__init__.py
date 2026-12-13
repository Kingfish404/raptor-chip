"""Modular payload source tables for verification/subsystem/vector_programs.py."""

from .core_sources import CORE_SOURCES
from .memory_sources import MEMORY_SOURCES
from .profile_system import PROFILE_SYSTEM, SYSTEM_SOURCES

SOURCES = {
    **CORE_SOURCES,
    **MEMORY_SOURCES,
    **SYSTEM_SOURCES,
}

__all__ = ["CORE_SOURCES", "MEMORY_SOURCES", "PROFILE_SYSTEM", "SOURCES", "SYSTEM_SOURCES"]
