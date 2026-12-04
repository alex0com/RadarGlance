#!/usr/bin/env bash
# Sets up RadarCast on Debian 13 with an NVIDIA GPU: a Python environment in ml/.venv
# with PyTorch built for the installed driver, then a quick GPU check.
#
#   ./setup.sh                 # NVIDIA GPU (RTX 5090)
#   TORCH_INDEX=https://download.pytorch.org/whl/rocm7.14 ./setup.sh   # AMD GPU (untested)
#   TORCH_INDEX=https://download.pytorch.org/whl/cpu ./setup.sh        # CPU only
set -euo pipefail
cd "$(dirname "$0")"

say() { printf '\n== %s\n' "$*"; }

say "Checking Python"
PY=python3
"$PY" -c 'import sys; assert sys.version_info >= (3, 11), sys.version' \
  || { echo "Python 3.11 or newer is needed (Debian 13 ships 3.13)."; exit 1; }
if ! "$PY" -c 'import ensurepip, venv' 2>/dev/null; then
  echo "python3-venv is missing. Installing it (needs sudo):"
  sudo apt-get update && sudo apt-get install -y python3-venv
fi

TORCH_PKG="torch"
if [ -z "${TORCH_INDEX:-}" ]; then
  say "Checking the NVIDIA driver"
  if ! command -v nvidia-smi >/dev/null 2>&1; then
    echo "nvidia-smi not found: install the NVIDIA driver first (see README.md, 'GPU driver')."
    exit 1
  fi
  nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader
  # The header says "CUDA Version: 13.0" on older drivers, "CUDA UMD Version: 13.4" on newer ones.
  CUDA_VER=$(nvidia-smi | sed -nE 's/.*CUDA[A-Za-z ]* Version: *([0-9]+\.[0-9]+).*/\1/p' | head -1)
  if [ -z "$CUDA_VER" ]; then
    # Fall back to the driver number: drivers from 580 on support CUDA 13.
    DRIVER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)
    if [ "${DRIVER%%.*}" -ge 580 ] 2>/dev/null; then CUDA_VER=13.0; fi
  fi
  echo "Driver supports CUDA ${CUDA_VER:-unknown}"
  MAJOR=${CUDA_VER%%.*}; MINOR=${CUDA_VER#*.}
  if [ "${MAJOR:-0}" -gt 13 ] || { [ "${MAJOR:-0}" -eq 13 ] && [ "${MINOR:-0}" -ge 4 ]; }; then
    TORCH_INDEX=https://download.pytorch.org/whl/cu134
  elif [ "${MAJOR:-0}" -ge 13 ]; then
    TORCH_INDEX=https://download.pytorch.org/whl/cu132
  elif [ "${MAJOR:-0}" -eq 12 ] && [ "${MINOR:-0}" -ge 9 ]; then
    TORCH_INDEX=https://download.pytorch.org/whl/cu129
    TORCH_PKG="torch==2.13.*"   # the newest PyTorch with a CUDA 12.9 build
  else
    echo "This driver is too old for the RTX 5090 builds of PyTorch (needs CUDA 12.9 or newer;"
    echo "13.x is best). Install a newer NVIDIA driver (see README.md, 'GPU driver') and rerun."
    exit 1
  fi
fi

say "Creating ml/.venv"
"$PY" -m venv .venv
.venv/bin/pip install --quiet --upgrade pip

say "Installing PyTorch from $TORCH_INDEX"
.venv/bin/pip install --quiet "$TORCH_PKG" --index-url "$TORCH_INDEX"

say "Installing the other packages"
.venv/bin/pip install --quiet -r requirements.txt

say "Checking PyTorch and the GPU"
.venv/bin/python - <<'EOF'
import torch
print("PyTorch", torch.__version__)
if not torch.cuda.is_available():
    print("No GPU visible to PyTorch: training would run on the CPU (very slow).")
    raise SystemExit(0)
name = torch.cuda.get_device_name(0)
cap = torch.cuda.get_device_capability(0)
mem = torch.cuda.get_device_properties(0).total_memory / 2**30
print(f"GPU: {name}, compute capability {cap[0]}.{cap[1]}, {mem:.0f} GB")
arch = f"sm_{cap[0]}{cap[1]}"
if torch.version.cuda and arch not in torch.cuda.get_arch_list():
    print(f"WARNING: this PyTorch build has no code for {arch}; reinstall with a newer CUDA build.")
x = torch.randn(8, 32, 256, 256, device="cuda")
conv = torch.nn.Conv2d(32, 32, 3, padding=1).cuda()
with torch.autocast("cuda", dtype=torch.bfloat16):
    y = conv(x)
torch.cuda.synchronize()
print("GPU test OK")
EOF

DATA_DIR=$(.venv/bin/python -c 'import yaml; print(yaml.safe_load(open("config.yaml"))["data_dir"])')
say "Data folder: $DATA_DIR"
if [ -d "$DATA_DIR" ] && [ -w "$DATA_DIR" ]; then
  df -h "$DATA_DIR" | tail -1
else
  echo "Not there yet or not writable. Create it on the NVMe drive, for example:"
  echo "  sudo mkdir -p $DATA_DIR && sudo chown \"\$USER\" $DATA_DIR"
  echo "(or change data_dir in config.yaml)"
fi

say "Done. Next: ./run.sh selftest"
