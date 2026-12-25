"""Offline suite for hand-edit. Fails (never skips) when the models or sample images are absent.

  python -B check_offline.py --models DIR --samples DIR --image PNG

No network and no fal key: fal is a mock; detection, mask and composite run for real.
"""
import argparse
import os
import sys
import unittest

if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--models", required=True)
    p.add_argument("--samples", required=True)
    p.add_argument("--image", required=True)
    a = p.parse_args()
    for path in (a.models, a.samples, a.image):
        if not os.path.exists(path):
            raise SystemExit(f"missing: {path}")
    os.environ.update(HAND_EDIT_MODELS=a.models, HAND_EDIT_SAMPLES=a.samples, HAND_EDIT_IMAGE=a.image)
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    suite = unittest.defaultTestLoader.discover(os.path.dirname(os.path.abspath(__file__)))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(not result.wasSuccessful() or bool(result.skipped))
