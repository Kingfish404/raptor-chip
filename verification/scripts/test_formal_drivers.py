#!/usr/bin/env python3
"""Check formal drivers: proof answers, ABC compatibility, abstraction and model audits, scope."""

from pathlib import Path
import sys
import unittest

_HERE = str(Path(__file__).resolve().parent)
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from formal_driver_tests import SCRIPTS, SMTBMC, TOOLS, WRAPPER, YOSYS
from formal_driver_tests.native_proofs import (
    ActivationExtensionTests,
    AllStateCertificateTest,
    BytePartitionTest,
    NativeCompletionGuardTests,
    NativeModelTests,
    NativeSmtbmcReceiptTests,
    NativeSvaTests,
    StoreCompositionTests,
)
from formal_driver_tests.qualification import (
    NativeQualificationEvidenceTests,
    QualificationEvidenceTests,
    QualificationFixture,
)
from formal_driver_tests.tool_wrappers import (
    AbcCompatibilityTest,
    GraphIdentityTest,
    ModelClassTest,
    NativeArtifactTests,
    PrimaryReplayTests,
    SnapshotOutputTests,
    StateAbstractionAudit,
    WitnessTests,
    fixture,
)

__all__ = [
    "AbcCompatibilityTest",
    "ActivationExtensionTests",
    "AllStateCertificateTest",
    "BytePartitionTest",
    "GraphIdentityTest",
    "ModelClassTest",
    "NativeArtifactTests",
    "NativeCompletionGuardTests",
    "NativeModelTests",
    "NativeQualificationEvidenceTests",
    "NativeSmtbmcReceiptTests",
    "NativeSvaTests",
    "PrimaryReplayTests",
    "QualificationEvidenceTests",
    "QualificationFixture",
    "SCRIPTS",
    "SMTBMC",
    "SnapshotOutputTests",
    "StateAbstractionAudit",
    "StoreCompositionTests",
    "TOOLS",
    "WRAPPER",
    "WitnessTests",
    "YOSYS",
    "fixture",
]

if __name__ == "__main__":
    unittest.main()
