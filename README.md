# Real-Valued FFT in Verilog: 16-point, 4-parallel, pipelined

![HDL](https://img.shields.io/badge/HDL-Verilog-blue)
![Tools](https://img.shields.io/badge/Tools-Xilinx%20Vivado-red)
![License](https://img.shields.io/badge/License-MIT-green)

A Verilog implementation of the 4-parallel pipelined real-valued FFT (RFFT) architecture of
Salehi, Amirfattahi and Parhi [1], for a 16-point transform.

Most signals that hardware processes (audio, sensor samples, image pixels) are real numbers. A
general complex FFT spends about half of its arithmetic on the redundant half of a real signal's
spectrum. A real-valued FFT architecture avoids that work: every wire in this core carries one
real number, and only the non-redundant outputs (bins 0 to 8) are computed.

## Features

- 16-point FFT of real input, **4 samples per clock** (one 16-sample frame every 4 clocks), fully pipelined
- Real datapaths only, following the paper's architecture stage by stage
- Constant word width through the pipeline: each butterfly stage halves its result, so the output is the FFT scaled by 1/16
- Parameterised data width (`WIDTH`) and twiddle-factor width (`TWIDDLE_WIDTH`)
- Self-checking testbench for every stage and for the full pipeline, against a Python model
- AXI4-Lite wrapper for Zynq, tested on a PYNQ-Z2 board

## Architecture

<p align="center">
  <img src="docs/images/fig7_4parallel_architecture.png" alt="Four-parallel pipelined architecture for the 16-point radix-2 RFFT" width="820">
</p>
<p align="center"><sub>Fig. 7 of [1]: the architecture implemented here. © IEEE, reproduced for reference.</sub></p>

The core is built from three primitives: a real butterfly (`real_bf.v`), a twiddle-factor
rotator (`rotator.v`) and a 2×2 switch (`switch1.v`). Each pipeline stage is one column of the
figure and one Verilog file.

| Stage | File | What it does | Hardware |
|---|---|---|---|
| 1 | `stage1.v` | Butterflies on samples N/2 apart | 2 butterflies |
| 2 | `stage2.v` | Butterfly on the sum lane; sign flip (Eq. 7 of [1]) and twiddle W<sup>k</sup> on the difference lane | 1 butterfly, 1 rotator |
| 3 | `stage3.v` | Reordering with switches and 2-clock delays, two butterflies, twiddle W<sup>2</sup> | 2 butterflies, 3 switches, 1 rotator |
| 4 | `stage4.v` | Reordering with switches and 1-clock delays, final butterflies | 2 butterflies, 2 switches |

The paper realises the W<sup>2</sup> multiplication in stage 3 with a canonical-signed-digit
multiplier (CSDM). This implementation uses a general rotator there.

<p align="center">
  <img src="docs/images/fig7_stage2_3_boundary.png" alt="Stage 2 to 3 reordering network" width="390">
  <img src="docs/images/fig7_stage3_4_boundary.png" alt="Stage 3 to 4 reordering network" width="390">
</p>
<p align="center"><sub>Details of Fig. 7 [1]: the reordering networks between stages 2 and 3 (left) and stages 3 and 4 (right). © IEEE.</sub></p>

## Interface

Top module: `top_stage1_stage2_stage3_stage4` (`verilog/rfft16_4parallel/rtl/`).

| Port | Direction | Description |
|---|---|---|
| `clk` | in | Clock |
| `rst_n` | in | Active-low synchronous reset |
| `in_valid` | in | High while a frame is being loaded |
| `x_k`, `x_k_n4`, `x_k_n2`, `x_k_3n4` | in | Samples x(k), x(k+4), x(k+8), x(k+12), signed `WIDTH`-bit |
| `out_valid` | out | High while results are output |
| `s4_p0` … `s4_p3` | out | Four results per clock, signed `WIDTH`-bit |

| Parameter | Default | Description |
|---|---|---|
| `WIDTH` | 16 | Data width in bits (two's complement, fixed point) |
| `TWIDDLE_WIDTH` | `WIDTH` | Twiddle-factor width in bits |

**Timing**
- A frame x[0..15] is loaded on 4 consecutive clocks with `in_valid` high: on clock k (k = 0 to 3), the inputs are x[k], x[k+4], x[k+8] and x[k+12].
- Frames can follow each other back to back. If there is an idle clock between two frames, reset the core before the next frame.
- The 16 outputs per frame are the real and imaginary parts of bins 0 to 8 (bins 0 and 8 are real), scaled by 1/16, in the architecture's own order. `unscramble()` in `python/models/2013architecture_N16_4parallel.py` maps them to bin order.

## Results

Synthesis on a Zynq-7020 (`xc7z020clg400-1`) with Vivado 2025.1, out of context, after place and
route, with `WIDTH = 16`, `TWIDDLE_WIDTH = 14` and registered inputs and outputs:

| LUT | FF | DSP | BRAM | Maximum clock (timing analysis) | Throughput |
|---|---|---|---|---|---|
| 414 | 576 | 8 | 0 | 79.2 MHz | 4 real samples per clock (317 MS/s at 79.2 MHz) |

**On hardware:** run on a PYNQ-Z2 board at 66.7 MHz through the AXI4-Lite wrapper, with 304 test frames.
Worst-case error against `numpy.fft.rfft` (inputs in [−1, 1), error at full FFT scale) for each twiddle width:

| Twiddle bits | 16 | 14 | 12 | 10 | 8 | 6 | 4 |
|---|---|---|---|---|---|---|---|
| Worst error | 0.0013 | 0.0018 | 0.0045 | 0.018 | 0.074 | 0.31 | 1.30 |

The core used 8 DSP blocks at every width from 16 down to 6 bits.

## Repository layout

```
docs/                        guides and figures
python/models/               Python models of the architecture
verilog/rfft16_4parallel/
    rtl/                     synthesisable core
    tb/                      self-checking testbenches
    axi/                     AXI4-Lite wrapper for Zynq
    pynq/                    PYNQ-Z2 board test: notebook, bitstream, build script
    Makefile                 runs the testbenches in the Vivado simulator
```

## Getting started

**Simulation** needs Vivado's simulator (`xvlog`, `xelab`, `xsim`) and GNU Make. The Makefile is written for Windows.

```
cd verilog/rfft16_4parallel
make                        # full pipeline (STAGE=top1234, the default)
make STAGE=1                # one stage: 1, 2, 3, 4, top12, top123, top1234pe or timed
make STAGE=3 wave           # same run, opened in the waveform viewer
make VIVADO_BIN=C:/Xilinx/Vivado/2025.1/bin   # if Vivado is not on PATH
```

Each testbench compares the core's output with values from the Python model and prints PASS or FAIL.

**Python models** (need `numpy`):

```
python python/models/2013architecture_N16_4parallel.py   # 4-parallel schedule vs flow graph vs numpy
python python/models/rfft16_dif_flowgraph.py             # flow graph [2] vs numpy
```

**On a PYNQ-Z2 board:** copy the bitstream, its `.hwh` file, the notebook and `rfft16_sw.py` from
[`verilog/rfft16_4parallel/pynq/`](verilog/rfft16_4parallel/pynq/README.md) to the board and run the notebook.
It compares the hardware with a bit-accurate model and with `numpy`. No Vivado needed.

## Documentation

- [PYNQ-Z2 board test](verilog/rfft16_4parallel/pynq/README.md): running the FFT on the board and reading the results
- [AXI4-Lite integration guide](docs/axi_lite_integration_guide.md): connecting the core to the Zynq processor
- [Stage 2 walkthrough](docs/stage2_explained.md): stage 2, line by line (written for an earlier revision)
- [Testbench walkthrough](docs/testbenches_explained.md): how the testbenches check the core (written for an earlier revision)

## References

1. S. A. Salehi, R. Amirfattahi and K. K. Parhi, "Pipelined Architectures for Real-Valued FFT and Hermitian-Symmetric IFFT With Real Datapaths," *IEEE Transactions on Circuits and Systems II: Express Briefs*, vol. 60, no. 8, pp. 507–511, 2013. doi: [10.1109/TCSII.2013.2268411](https://doi.org/10.1109/TCSII.2013.2268411)
2. M. Garrido, K. K. Parhi and J. Grajal, "A Pipelined FFT Architecture for Real-Valued Signals," *IEEE Transactions on Circuits and Systems I: Regular Papers*, vol. 56, no. 12, pp. 2634–2643, 2009. doi: [10.1109/TCSI.2009.2017125](https://doi.org/10.1109/TCSI.2009.2017125)

## License

The code is released under the [MIT License](LICENSE). The figures in `docs/images/` are taken
from [1], are © IEEE, and are not covered by the MIT License.
