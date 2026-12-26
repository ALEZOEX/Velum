#!/usr/bin/env python3
"""Compatibility entry point for the original Linux builder."""
from pathlib import Path
import runpy
import sys

sys.argv[1:1] = ['--target', 'linux']
runpy.run_path(str(Path(__file__).with_name('build-desktop-core.py')), run_name='__main__')
