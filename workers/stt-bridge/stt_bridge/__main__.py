"""Module entry point for `python -m stt_bridge`."""

from .worker import main

if __name__ == "__main__":
    raise SystemExit(main())
