# RadarCast: training a 0–2 hour rain forecast

Scripts that train the rain forecast for QuickRadarGlance on a Linux machine with an NVIDIA
GPU (built for Debian 13 with an RTX 5090, 128 GB RAM and a 4 TB NVMe drive). The result is
a Core ML model the app runs on the phone, using the radar frames it already downloads.

## What it does

1. **Ingest:** downloads NOAA MRMS base reflectivity (the data behind the app's opengeo radar)
   from NOAA's free AWS archive. It keeps one frame every 10 minutes, on a 0.02° grid (about
   2 km), stored as one byte per pixel.
2. **Train:** a U-Net (25M parameters) sees the last hour (6 frames) of a 512 × 512 km
   tile. It predicts the chance of light, moderate and heavy rain (20, 30, 40 dBZ) at each
   10-minute step up to 2 hours. Training adds noise to the input radar, so the model copes
   with radar the app rebuilds from opengeo's PNG colors.
3. **Evaluate:** scores the model on a held-out year it never trained on. It compares the
   model with forecasts that need no ML: radar stays as it is, and radar keeps moving the
   way it was moving. It writes an HTML report with charts and example maps.
4. **Export:** converts the model to Core ML (8-bit weights, about 24 MB). It also writes
   `model_spec.json`, which says exactly how the app must build the inputs and read the
   output.
5. **WMS check (optional):** runs the model on live radar fetched the way the phone fetches
   it, and compares that with the archive's version of the same radar.

## Setup

### GPU driver

RTX 50-series cards need NVIDIA's open kernel modules and a recent driver. Check:

```sh
nvidia-smi
```

It should list the RTX 5090 and show `CUDA Version` (newer drivers: `CUDA UMD Version`) 13.0 or
higher (12.9 also works). If it
doesn't, Debian's packaged driver is too old. Install a newer driver (with the open kernel
modules) from NVIDIA's CUDA repository for Debian, reboot, and check again.

### Data folder

Pick a folder on the NVMe drive and set `data_dir` in `config.yaml` (default
`/data/radarcast`):

```sh
sudo mkdir -p /data/radarcast && sudo chown "$USER" /data/radarcast
```

### Python environment

```sh
cd ml
./setup.sh          # creates ml/.venv with PyTorch for your driver, then tests the GPU
./run.sh selftest   # every stage on synthetic storms, about a minute, no downloads
```

`setup.sh` needs `python3-venv` (it installs it with sudo if missing). Every stage runs
through `./run.sh`, which uses that environment and keeps a log in `ml/logs/`.

## Run it

Long stages keep running if the SSH session drops when started inside `tmux`
(`sudo apt install tmux`, `tmux new -s radar`, detach with Ctrl-b d, `tmux attach -t radar`).

### 1. Pilot: one month (do this first)

```sh
./run.sh --config config.pilot.yaml all --name pilot
```

October 2026: about 8 GB downloaded, 28 GB on disk, a short training run. It shows real
download speed, training speed (the log prints samples/s and hours left) and a first report
in `/data/radarcast/pilot/runs/pilot/report/report.html`. A month is too little data for a
good model; the pilot checks that everything works.

### 2. Full run

```sh
./run.sh all            # ingest, train, evaluate, export
```

Or one stage at a time:

```sh
./run.sh ingest         # June 2023 to Nov 2026: ~180 GB download, ~1.2 TB on disk
./run.sh status         # progress: days downloaded, disk space, training epochs
./run.sh train          # resumes from the last epoch if stopped
./run.sh evaluate
./run.sh export
```

Timings measured in the pilot on the RTX 5090 machine:

- **Ingest:** about 1.5–2 hours (about 58 s per day in each of 12 processes). It skips days
  already finished, so you can stop it and rerun.
- **Train:** about 3.5–4 hours: 50 epochs of 96,000 tiles at about 400 tiles per second.
  The first steps are slow while PyTorch compiles the model.
- **Evaluate:** a few minutes.

### 3. Read the report

Open `runs/main/report/report.html` in the data folder. The model is worth shipping if:

- its **CSI** is clearly higher and its **Brier score** clearly lower than the best no-ML
  forecast ("Motion + neighbourhood") from 30 to 120 minutes; and
- its **reliability** curves stay near the diagonal, so a forecast of 70% means rain about
  70% of the time.

### 4. Check it on radar as the phone sees it

```sh
./run.sh wms-check --name main
```

Run it while it's raining somewhere in the US (opengeo keeps only the last 2 hours). It
compares the model's forecasts from opengeo's PNGs with its forecasts from the archive's
values for the same places and times. They should mostly agree.

### 5. Into the app

Copy `runs/main/export/` to a Mac:

- `python verify_on_mac.py` checks that Core ML gives the same answers as PyTorch.
- `RadarCast.mlpackage` goes into the Xcode project.
- `model_spec.json` describes the inputs: six frames 10 minutes apart, fetched from opengeo
  as a 256 × 256 lat/lon (EPSG:4326) image centred on the user. It also describes the
  output layout.

## Configuration

Everything is in `config.yaml`. The settings most likely to change:

| Setting | Default | Notes |
|---|---|---|
| `data_dir` | `/data/radarcast` | On the NVMe drive |
| `periods.train` / `periods.test` | Jun 2023–Nov 2025 / Dec 2025–Nov 2026 | ~0.9 GB of disk per day |
| `val_every_nth_week` | 8 | Weeks held out of training to pick the best epoch |
| `ingest.processes` | 12 | Days downloaded in parallel |
| `train.epochs`, `train.steps_per_epoch` | 50, 3000 | Longer training if the scores are still improving |
| `train.batch_size` | 32 | Fits easily in 32 GB of GPU memory |
| `train.num_workers` | 16 | Processes reading tiles from disk |

To try a variation without touching the main run, train it under another name
(`./run.sh train --name bigger`) after changing the config; each run has its own folder.
Delete a run's `last.pt` to train it again from scratch.

## Stages and options

| Command | Does |
|---|---|
| `ingest [--from DATE] [--to DATE] [--redo-incomplete] [--max-slots N]` | Download and prepare frames |
| `train [--name N] [--max-steps N] [--no-compile] [--workers N]` | Train, resuming if possible |
| `evaluate [--name N] [--samples N]` | Test-year report |
| `export [--name N]` | Core ML package and spec |
| `wms-check [--name N] [--boxes N]` | Compare with live opengeo radar |
| `all [--name N]` | Ingest, train, evaluate, export |
| `status` | Progress |
| `selftest [--keep]` | Every stage on synthetic data |

Put `--config FILE` before the command to use another config (as with the pilot).

## The AMD machine (optional)

PyTorch also has ROCm builds for AMD GPUs. This is untested with the R9700:

```sh
TORCH_INDEX=https://download.pytorch.org/whl/rocm7.14 ./setup.sh
```

The AMD machine can run a second experiment, such as a different config under another
`--name`, on its own copy of the data. A single training run can't be split across an
NVIDIA and an AMD GPU.

## Files

```
ml/
  config.yaml          settings for the full run
  config.pilot.yaml    one-month pilot (inherits config.yaml)
  setup.sh, run.sh     environment and launcher
  radarcast/
    ingest.py          download, decode (GRIB2), store
    grid.py            grid, one-byte encoding, block layout on disk
    data.py            tiles, sampling, inputs and targets
    model.py           U-Net and loss
    train.py           training loop with checkpoints
    baselines.py       no-ML forecasts
    metrics.py         CSI, Brier score, reliability
    evaluate.py        test report
    export.py          Core ML conversion and spec
    wms_check.py       live comparison with opengeo
    selftest.py        synthetic end-to-end test
```

Data layout in `data_dir`: `frames/YYYYMMDD.npy` (frames), `.stats.npy` (rain per block),
`.json` (written when the day is finished), `index/` (fixed validation and test samples),
`runs/<name>/` (checkpoints, `metrics.csv`, `report/`, `export/`).
