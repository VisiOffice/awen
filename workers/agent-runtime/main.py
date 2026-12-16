#!/usr/bin/env python3
"""Entry point for the Awen hosted agent runtime worker."""

from agent_runtime.worker import main

if __name__ == "__main__":
    raise SystemExit(main())
