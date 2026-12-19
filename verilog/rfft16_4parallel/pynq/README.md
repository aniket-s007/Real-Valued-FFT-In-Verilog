# PYNQ-Z2 board test

Runs the 16-point RFFT core on a PYNQ-Z2 board. A Jupyter notebook sends 16 samples to the
FPGA over AXI4-Lite, reads the 16 results back, and compares them with:

1. **a bit-accurate model of the RTL** (`host/rfft16_sw.py`): must match exactly;
2. **`numpy.fft.rfft`**: a small difference is expected, because the core uses 16-bit words and 14-bit twiddles.

## Files

```
host/rfft16_pynq.ipynb          the notebook to run on the board
host/rfft16_sw.py               bit-accurate model and helper functions
deploy/rfft16.bit               bitstream (WIDTH = 16, TWIDDLE_WIDTH = 14, 66.7 MHz)
deploy/rfft16.hwh               hardware description read by PYNQ
tb/tb_rfft16_axil.v             testbench for the AXI4-Lite wrapper
scripts/build_bitstream.tcl     Vivado build: block design to bitstream
scripts/check_sim_frames.py     compares the simulation output with the model
Makefile                        make sim, make bitstream, make clean
```

The wrapper itself is [`../axi/rfft16_axil.v`](../axi/rfft16_axil.v).

## Run it on the board

You need a PYNQ-Z2 that boots from its PYNQ SD card and is connected by Ethernet. Vivado is not needed.

1. Open Jupyter on the board in a browser. On a direct cable the default address is `http://192.168.2.99:9090`.
2. Upload these four files into the **same folder**: `rfft16.bit` and `rfft16.hwh` from `deploy/`,
   `rfft16_pynq.ipynb` and `rfft16_sw.py` from `host/`.
3. Open the notebook and choose **Kernel > Restart & Run All**.

**What a correct run shows**

- `ID register: 0x52463136`
- `bit-exact match  : True`
- `frames where hardware != model     : 0`
- a worst error against numpy of about 0.0018 over the 304 test frames

## Results on the board

Measured with this bitstream design at 66.7 MHz, over 304 frames (random, full-scale and extreme inputs).
Errors are at full FFT scale, where an output can reach 16.

| Measurement | Value |
|---|---|
| Worst error against `numpy.fft.rfft` | 0.0018 |
| Mean of the per-frame worst errors | 0.0008 |
| Core time for one frame | 11 clocks = 0.165 µs |
| `numpy.fft.rfft` on the board's ARM processor | 54.6 µs |

The core time does not include moving the data. Python writes and reads each register separately, so a
complete frame driven from the notebook takes longer than numpy does. Fast transfers need a streaming
interface with DMA.

Complete design, including the processor bus logic: 976 LUT, 1248 FF, 8 DSP, 0 BRAM.

## Register map

Base address `0x40000000`.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `0x00` | CTRL | W | bit 0: start a frame |
| `0x04` | STATUS | R | bit 0: done, bit 1: busy, bit 2: timeout |
| `0x08` | CYCLES | R | clocks from the first input to the last output |
| `0x0C` | ID | R | `0x52463136` ("RF16") |
| `0x40 + 4n` | IN[n] | R/W | sample x[n], Q1.15 (value × 32768) |
| `0x80 + 4n` | OUT[n] | R | raw result n, sign-extended |

`unscramble()` in `rfft16_sw.py` turns the raw results into bins X[0] to X[8] and undoes the core's 1/16 scaling.

The wrapper resets the core before every frame, because the core needs a reset after any idle clock between frames.

## Simulate or rebuild

Both need Vivado and GNU Make on Windows. If Vivado is not on `PATH`, add `VIVADO_BIN=<Vivado bin folder>`.

```
make sim          # 9 frames through the AXI4-Lite wrapper, checked against the bare core and the model
make bitstream    # builds rfft16.bit and rfft16.hwh into deploy/ (several minutes)
```

`make bitstream` also needs the PYNQ-Z2 board files installed in Vivado. It stops with an error if timing
is not met, because such a bitstream can give wrong results without any warning. The design meets 66.7 MHz with
0.76 ns to spare, so its limit is about 70 MHz. Set the environment variable `FCLK_MHZ` to try another clock.

## Troubleshooting

| Problem | What to check |
|---|---|
| `Overlay()` fails | `.bit` and `.hwh` must be in the same folder with the same base name. On an older PYNQ image, use the fallback at the end of the notebook. |
| ID register is wrong | The bitstream did not load, or the base address is wrong. Print `ol.ip_dict`. |
| Hardware and model differ on every frame | The four files come from different builds, or the widths in `rfft16_sw.py` do not match the bitstream. |
| Wrong results only on the board | The clock is too fast. `Clocks.fclk0_mhz` should be about 66.7. |
