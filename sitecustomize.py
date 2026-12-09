sudo tee /opt/yvonta-cortex-cpu/venv/lib/python3.14/site-packages/sitecustomize.py >/dev/null <<'EOF'
import sys
import types

try:
    import audioop  # noqa: F401
except ImportError:
    try:
        import audioop_lts as _audioop
        sys.modules["audioop"] = _audioop
        sys.modules["pyaudioop"] = _audioop
    except ImportError:
        mod = types.ModuleType("audioop")
        class AudioopError(Exception):
            pass
        mod.error = AudioopError
        def _noop(*args, **kwargs):
            return args[0] if args else b""
        for fn in (
            "add", "adpcm2lin", "alaw2lin", "avg", "avgpp", "bias", "byteswap",
            "cross", "findfactor", "findfit", "findmax", "getsample", "lin2adpcm",
            "lin2alaw", "lin2lin", "lin2ulaw", "max", "maxpp", "minmax", "mul",
            "ratecv", "reverse", "rms", "tomono", "tostereo", "ulaw2lin",
        ):
            setattr(mod, fn, _noop)
        sys.modules["audioop"] = mod
        sys.modules["pyaudioop"] = mod
EOF

sudo systemctl restart yvonta-cortex-cpu
sleep 2
systemctl status yvonta-cortex-cpu --no-pager -l
