# Connecting `top_stage1_stage2_stage3_stage4` to the Zynq PS over AXI4-Lite

A from-scratch, step-by-step guide to doing what `pynq/` already does, but
written so you build it yourself in the Vivado GUI and understand every
decision along the way. The already-working files
(`pynq/rtl/rfft16_axil.v`, `pynq/scripts/build_bitstream.tcl`) are your
answer key — build your own first, then diff against them if something
doesn't match.

---

## 1. Why your core can't just plug into the PS directly

Open `rtl/top_stage1_stage2_stage3_stage4.v`. Its ports are:

```verilog
module top_stage1_stage2_stage3_stage4 #(
    parameter WIDTH = 16, parameter TWIDDLE_WIDTH = WIDTH
) (
    input  wire                    clk, rst_n, in_valid,
    input  wire signed [WIDTH-1:0] x_k, x_k_n4, x_k_n2, x_k_3n4,
    output wire                    out_valid,
    output wire signed [WIDTH-1:0] s4_p0, s4_p1, s4_p2, s4_p3
);
```

That's a 4-wide, free-running pipeline, not an AXI peripheral. Three facts
about it drive every decision in this guide:

1. **It takes 4 parallel samples per clock, for 4 clocks, to load one
   16-sample frame.** `x_k` carries `x(k)`, `x_k_n4` carries `x(k+4)`, and
   so on, for `k = 0..3`. There's no "load this address" concept — the
   whole frame streams in positionally.
2. **It needs `in_valid` gapless for those 4 clocks.** The internal stage
   counters (`stage3`/`stage4`) advance on every active clock; a gap mid-
   frame desyncs them for the *next* frame. This is a known, documented
   limitation (see `PROJECT_LOG.md`) — the workaround used everywhere in
   this project is: **reset the core before every single frame**, not
   just rely on a clean start.
3. **It has no backpressure.** `out_valid` just pulses when results are
   ready, 11 clocks after the first input clock (4 to load + ~7 pipeline
   depth). Nothing waits for you to be ready to receive it.

An AXI4-Lite slave, on the other hand, is a completely different contract:
a software-visible register file that a CPU reads and writes one 32-bit
word at a time, at its own pace, with no notion of "gapless" or "4 lanes."
**The wrapper's entire job is to translate between these two worlds**:
buffer a whole frame from slow register writes, then release it into the
core all at once, gapless, after resetting the core — then buffer the
core's output back out into registers the CPU can read at its own pace.

This is the same translation job regardless of which AXI flavor you pick;
AXI4-Lite just happens to make "buffer first, feed later" the *only*
option, because a register write is one word at a time by definition.
(Compare: AXI4-Stream could, in principle, hand the wrapper 4 words at
once per beat — see `pynq_axis/` for that version.)

---

## 2. AXI4-Lite in just enough detail to write this wrapper

AXI4-Lite has five independent channels, each a simple valid/ready
handshake:

| channel | direction | carries |
|---|---|---|
| AW (write address) | master -> slave | the address being written |
| W (write data) | master -> slave | the 32-bit data + byte strobes |
| B (write response) | slave -> master | "write done" acknowledgement |
| AR (read address) | master -> slave | the address being read |
| R (read data) | slave -> master | the 32-bit data + "read done" |

A transfer happens on a clock edge where both `*valid` and `*ready` are
high for that channel, at the same time — that's the whole handshake rule.
A write needs AW and W to both fire (your slave can require them
simultaneously, which is the simplest legal implementation and what this
wrapper does) before it raises `bvalid`. A read is simpler: AR fires, then
your slave supplies the data on R.

You do **not** need to memorize the full AXI4 spec to write this. You need
exactly the handshake pattern above, instantiated twice (once per
direction), which is what section 4 walks through.

---

## 3. Designing the register map

Before writing a single line of RTL, decide what the CPU-visible registers
are. This is a design decision, not something AXI forces on you — here is
the one this project settled on, and why each entry exists:

| offset | name | R/W | purpose |
|---|---|---|---|
| `0x00` | CTRL | W | bit 0 = `start`: begin one frame |
| `0x04` | STATUS | R | bit 0 = `done`, bit 1 = `busy`, bit 2 = `err` (timeout) |
| `0x08` | CYCLES | R | clock count from `start` to the last output captured — lets Python sanity-check the core actually ran the right number of cycles |
| `0x0C` | ID | R | a fixed constant (`"RF16"` as ASCII hex) — the first thing Python should read, to confirm it's talking to the right peripheral at the right address before trusting anything else |
| `0x40`–`0x7C` | `IN[0..15]` | W | the 16 input samples of one frame, in plain `x[0..15]` order |
| `0x80`–`0xBC` | `OUT[0..15]` | R | the 16 raw core outputs (`s4[]`) of the last completed frame |

Why 16 separate IN/OUT registers instead of, say, one FIFO-style
data-port register? Because AXI4-Lite registers are **randomly
addressable** — the CPU can read `OUT[3]` without having read `OUT[0..2]`
first, which makes the Python side trivial (just read 16 fixed addresses
into a list) and makes individual registers easy to inspect by hand while
debugging. A FIFO would need its own empty/full flags and a strict read
order; not worth it for only 16 words.

Why `CTRL`/`STATUS` as separate registers rather than one combined
register? Mainly convention — `CTRL` is write-only semantically (it's a
pulse, not a state), `STATUS` is read-only, and keeping them apart avoids
any read-modify-write hazard on the control bit.

Decide your own map now if you want it to differ — just keep the shape:
one start bit, one status word, and two 16-word blocks. Everything below
assumes the table above; adjust addresses if yours differs.

---

## 4. Writing the wrapper RTL

### 4.1 Port list — and the naming trick that avoids IP packaging

```verilog
module rfft16_axil #(
    parameter WIDTH = 16, parameter TWIDDLE_WIDTH = 14
) (
    input  wire         s_axi_aclk,
    input  wire         s_axi_aresetn,

    input  wire [7:0]   s_axi_awaddr,
    input  wire [2:0]   s_axi_awprot,
    input  wire         s_axi_awvalid,
    output reg          s_axi_awready,
    input  wire [31:0]  s_axi_wdata,
    input  wire [3:0]   s_axi_wstrb,
    input  wire         s_axi_wvalid,
    output reg          s_axi_wready,
    output wire [1:0]   s_axi_bresp,
    output reg          s_axi_bvalid,
    input  wire         s_axi_bready,

    input  wire [7:0]   s_axi_araddr,
    input  wire [2:0]   s_axi_arprot,
    input  wire         s_axi_arvalid,
    output reg          s_axi_arready,
    output reg  [31:0]  s_axi_rdata,
    output wire [1:0]   s_axi_rresp,
    output reg          s_axi_rvalid,
    input  wire         s_axi_rready
);
```

`s_axi_awaddr`/`s_axi_araddr` are only 8 bits wide — that's `2^8 = 256`
bytes of address space, i.e. 64 32-bit registers, comfortably covering
`0x00` through `0xBC`. Size yours to whatever your map actually needs; it
doesn't have to be 8 bits.

**The naming is not cosmetic.** When you drop this module into a Vivado
block design as a "Module Reference," Vivado's IP Integrator inspects the
port names and widths and automatically recognizes the `s_axi_*` group as
one bundled AXI4-Lite slave interface, plus `s_axi_aclk`/`s_axi_aresetn` as
its clock/reset — *without* you running the "Package IP" wizard at all.
This only works if the names and widths exactly match AXI4-Lite's
convention (`awaddr`, `awvalid`, `awready`, …, prefixed consistently). Get
a name wrong and Vivado just treats it as a bundle of plain scalar ports
instead of an AXI interface, and nothing downstream works.

### 4.2 Write channel (AW + W + B)

```verilog
wire        wr_fire = s_axi_awready & s_axi_awvalid & s_axi_wready & s_axi_wvalid;
wire [5:0]  wr_word = s_axi_awaddr[7:2];   // drop the byte-within-word bits

always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
        s_axi_awready <= 1'b0;
        s_axi_wready  <= 1'b0;
        s_axi_bvalid  <= 1'b0;
    end else begin
        if (!s_axi_awready && s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid) begin
            s_axi_awready <= 1'b1;
            s_axi_wready  <= 1'b1;
        end else begin
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
        end

        if (wr_fire && !s_axi_bvalid)
            s_axi_bvalid <= 1'b1;
        else if (s_axi_bvalid && s_axi_bready)
            s_axi_bvalid <= 1'b0;
    end
end
```

Read this as: "accept one AW+W pair at a time (both must already be
valid), pulse `ready` for exactly one cycle, then raise `bvalid` until the
master acknowledges it with `bready`." `wr_word` turns the byte address
into a register index (`>>2`, since every register is 4 bytes) — you'll
use it to decide *which* register a given write targets.

`wr_fire` is the actual "a write transfer happened this cycle" signal —
every place you want a write to take effect (the `CTRL` start bit, the
`IN[]` registers) keys off this same wire with a match on `wr_word`.

### 4.3 Read channel (AR + R)

```verilog
reg [31:0] rd_data;
always @(*) begin
    rd_data = 32'd0;
    case (rd_word[5:4])
        2'b00:   case (rd_word[3:0])          // CTRL/STATUS/CYCLES/ID block
                     4'd1: rd_data = {29'd0, err, busy, done};
                     4'd2: rd_data = cycles;
                     4'd3: rd_data = ID_VALUE;
                     default: rd_data = 32'd0;
                 endcase
        2'b01:   rd_data = {{(32-WIDTH){in_reg[rd_word[3:0]][WIDTH-1]}},  in_reg[rd_word[3:0]]};
        2'b10:   rd_data = {{(32-WIDTH){out_reg[rd_word[3:0]][WIDTH-1]}}, out_reg[rd_word[3:0]]};
        default: rd_data = 32'd0;
    endcase
end

always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
        s_axi_arready <= 1'b0; s_axi_rvalid <= 1'b0; s_axi_rdata <= 32'd0;
    end else begin
        if (!s_axi_arready && s_axi_arvalid && !s_axi_rvalid)
            s_axi_arready <= 1'b1;
        else
            s_axi_arready <= 1'b0;

        if (s_axi_arready && s_axi_arvalid && !s_axi_rvalid) begin
            s_axi_rvalid <= 1'b1;
            s_axi_rdata  <= rd_data;
        end else if (s_axi_rvalid && s_axi_rready) begin
            s_axi_rvalid <= 1'b0;
        end
    end
end
```

`rd_data` is a plain combinational mux over the address — this is the
register map from section 3 translated directly into Verilog, decoded two
bits at a time (`rd_word[5:4]` picks the block: control/status, `IN[]`, or
`OUT[]`; `rd_word[3:0]` picks the word within it). Sign-extension on the
`IN`/`OUT` reads (`{{(32-WIDTH){...}}, ...}`) matters because your samples
are `WIDTH`-bit signed values living inside 32-bit registers — without it,
a negative sample would read back as a large *positive* 32-bit number.

### 4.4 The frame sequencer — the actual design work

Everything above is boilerplate you'd write identically for *any*
AXI4-Lite peripheral. This part is specific to your core's three
constraints from section 1:

```verilog
localparam [1:0] S_IDLE=0, S_RESET=1, S_FEED=2, S_WAIT=3;

wire busy  = (state != S_IDLE);
wire start = wr_fire && (wr_word == 6'd0) && s_axi_wdata[0] && !busy;

always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
        state <= S_IDLE; core_rst_n <= 1'b1; /* ... */
    end else case (state)
        S_IDLE:  if (start) begin
                     state <= S_RESET; core_rst_n <= 1'b0; rst_cnt <= 0;
                 end
        S_RESET: begin                         // hold the core in reset 2 cycles
                     rst_cnt <= rst_cnt + 1;
                     if (rst_cnt == 1) begin core_rst_n <= 1'b1; state <= S_FEED; feed_k <= 0; end
                 end
        S_FEED:  begin                         // 4 gapless input cycles
                     feed_k <= feed_k + 1;
                     if (feed_k == 3) state <= S_WAIT;
                 end
        S_WAIT:  begin                         // wait for out_valid x4, with a timeout
                     timeout_cnt <= timeout_cnt + 1;
                     if (timeout_cnt == 255) begin err <= 1; done <= 1; state <= S_IDLE; end
                 end
    endcase
end
```

Map this directly back to section 1's three facts:

- **`S_RESET` exists solely because of fact #2** (the core must be reset
  before every frame, not just once at power-up). `core_rst_n` feeds
  `rst_n` on your core instance; two cycles is enough margin for the reset
  to actually register before you start feeding.
- **`S_FEED` exists solely because of fact #1**: it drives `core_in_valid`
  high for exactly 4 clocks (`feed_k` counts 0..3) while selecting which
  4 of your 16 `IN[]` registers go on `x_k`/`x_k_n4`/`x_k_n2`/`x_k_3n4`
  this cycle:

  ```verilog
  wire core_in_valid = (state == S_FEED);
  wire signed [WIDTH-1:0] x_k     = in_reg[{2'b00, feed_k}];  // IN[0..3]
  wire signed [WIDTH-1:0] x_k_n4  = in_reg[{2'b01, feed_k}];  // IN[4..7]
  wire signed [WIDTH-1:0] x_k_n2  = in_reg[{2'b10, feed_k}];  // IN[8..11]
  wire signed [WIDTH-1:0] x_k_3n4 = in_reg[{2'b11, feed_k}];  // IN[12..15]
  ```

  This is just the inverse of the core's own naming: `x_k` wants
  `x(0),x(1),x(2),x(3)` over 4 cycles, which is `IN[0],IN[1],IN[2],IN[3]`
  — i.e. `in_reg[feed_k]` with the top two address bits fixed at `00`.
  `x_k_n4` wants `x(4),x(5),x(6),x(7)`, i.e. `in_reg[4+feed_k]`, which is
  the same `in_reg[{2'b01, feed_k}]` trick, and so on.
- **`S_WAIT` with a timeout exists solely because of fact #3** (no
  backpressure, and nothing stops a misbehaving core from never pulsing
  `out_valid`). Without the timeout, a single bad frame would leave
  `busy` stuck high forever and hang the CPU's next `start` write.

### 4.5 Output capture

`cap_idx`, `done` and `state` are also driven by the sequencer in 4.4, and a
register must only be assigned from **one** `always` block. So this part goes
*inside* the 4.4 block, right after its `endcase`:

```verilog
        // inside the 4.4 sequencer block, after endcase
        if (core_out_valid && busy && cap_idx != 4) begin
            cap_idx <= cap_idx + 1;
            if (cap_idx == 3) begin done <= 1'b1; state <= S_IDLE; end
        end
```

Only the `out_reg` writes get their own block:

```verilog
always @(posedge s_axi_aclk) begin
    if (core_out_valid && busy && cap_idx != 4) begin
        case (cap_idx[1:0])
            0: begin out_reg[0]<=s4_p0; out_reg[1]<=s4_p1; out_reg[2]<=s4_p2;  out_reg[3]<=s4_p3;  end
            1: begin out_reg[4]<=s4_p0; out_reg[5]<=s4_p1; out_reg[6]<=s4_p2;  out_reg[7]<=s4_p3;  end
            2: begin out_reg[8]<=s4_p0; out_reg[9]<=s4_p1; out_reg[12]<=s4_p2; out_reg[13]<=s4_p3; end
            3: begin out_reg[10]<=s4_p0;out_reg[11]<=s4_p1;out_reg[14]<=s4_p2; out_reg[15]<=s4_p3; end
        endcase
    end
end
```

The core pulses `out_valid` 4 times total (once per output group), and
each pulse hands you 4 of the 16 `s4[]` values at specific indices — this
mapping is **not** a simple `0,1,2,3 / 4,5,6,7 / ...` sequence because of
how the core's own internal stages scramble bin order internally; it has
to match whatever your testbench already proved is the correct
index-to-output mapping for `top_stage1_stage2_stage3_stage4`. **Don't
guess this part** — pull it directly from your own already-passing
testbench's capture logic (`tb/tb_top_stage1_stage2_stage3_stage4.v`),
since that's the one place in the project that's already been checked
against the Python golden model.

### 4.6 Instantiating your core

```verilog
top_stage1_stage2_stage3_stage4 #(.WIDTH(WIDTH), .TWIDDLE_WIDTH(TWIDDLE_WIDTH)) u_core (
    .clk(s_axi_aclk), .rst_n(core_rst_n & s_axi_aresetn), .in_valid(core_in_valid),
    .x_k(x_k), .x_k_n4(x_k_n4), .x_k_n2(x_k_n2), .x_k_3n4(x_k_3n4),
    .out_valid(core_out_valid),
    .s4_p0(s4_p0), .s4_p1(s4_p1), .s4_p2(s4_p2), .s4_p3(s4_p3)
);
```

Note `core_rst_n & s_axi_aresetn`: the core resets both when the sequencer
explicitly resets it per-frame (`core_rst_n`), *and* whenever the whole
AXI bus resets (`s_axi_aresetn`) — the core should never run with a stale
`core_rst_n` left over from before a global reset.

---

## 5. Simulate before touching Vivado's block design

Per this project's standing rule: validate in simulation before anything
Vivado-GUI-shaped. Write a testbench that drives `s_axi_*` directly (no
real AXI master needed — just toggle the handshake signals from the
testbench, the same way `pynq/tb/tb_rfft16_axil.v` does): write each `IN[]`
register, write `CTRL=1`, poll `STATUS` until `done`, read `OUT[]` back,
and compare against your Python golden model bit-for-bit. Don't open
Vivado's IP Integrator until this passes — a bug caught in simulation
costs you seconds to fix; the same bug caught after a 5-minute
synthesis+implementation run costs you 5 minutes per iteration.

---

## 6. Building the block design in Vivado (GUI)

With the wrapper simulated and passing, now build the actual hardware
project. (If you are using the board-verified wrapper unchanged, you can
skip the simulation in section 5.)

1. **File > Project > New.**
   - **Create the project outside the repository folder**, in a short,
     writable path. Vivado fails with ERROR 17-1293 if the project folder
     is read-only.
   - Choose **RTL Project** and add 10 core files from `rtl/` (`real_bf.v`,
     `rotator.v`, `switch1.v`, `stage1.v`..`stage4.v`,
     `top_stage1_stage2.v`, `top_stage1_stage2_stage3.v`,
     `top_stage1_stage2_stage3_stage4.v`) plus **exactly one** wrapper file
     (yours, or `pynq/rtl/rfft16_axil.v`, or `Guide/axi_lite_top.v`; the
     last two define the same module, so never add both).
   - Do not add any testbench.
   - Part: pick the **PYNQ-Z2** board on the Boards tab
     (`tul.com.tw:pynq-z2:part0`, device `xc7z020clg400-1`).
2. **IP Integrator > Create Block Design.** Give it a name.
3. **Add IP (`+` in the Diagram canvas) > ZYNQ7 Processing System.**
   Click the green **"Run Block Automation"** banner that appears above
   the diagram — accept the defaults (board preset, `FIXED_IO`/`DDR` made
   external). This wires up the parts of the PS you don't need to think
   about (DDR controller, fixed I/O) automatically.
4. **Double-click the Zynq block** to open its customization GUI.
   - **PS-PL Configuration > AXI Non Secure Enablement > GP Master AXI
     Interface**: confirm **M AXI GP0** is ticked. This is the AXI *master*
     port the CPU's software drives your wrapper through.
   - **Clock Configuration > PL Fabric Clocks**: set **FCLK_CLK0** to
     66.7 MHz. The "actual frequency" shown will be about 66.667 MHz; that
     is expected, because the clock is made by integer division. Click OK.
5. **Right-click the empty canvas > Add Module** and pick `rfft16_axil` (or
   your wrapper's name). A module added this way is a "Module Reference"; it
   does not appear in the Add IP (`+`) search list. Vivado will read its
   ports and, because of the naming convention from §4.1, show it in the
   diagram with one already-bundled `s_axi` interface pin, instead of two
   dozen separate scalar pins. If it *doesn't* bundle them, stop and
   check your port names/widths against §4.1 exactly — this is the most
   common place this step goes wrong.
6. **Click the green "Run Connection Automation" banner**, or right-click
   the wrapper's `s_axi` pin > **Run Connection Automation**. Select it,
   and for **Master** pick `/processing_system7_0/M_AXI_GP0`. Accept the
   defaults (it will insert an AXI Interconnect IP and wire the clocks
   automatically).
7. **Address Editor tab** (next to Diagram): confirm your wrapper's
   register space shows up with some base address assigned (Vivado picks
   one automatically — note it down, you'll need it in Python later).
   If it's missing, right-click your peripheral's address block >
   **Assign Address**.
8. **Tools > Validate Design** (or `F6`). Fix anything it flags before
   moving on — a clean validate here is what `validate_bd_design` checks
   for in the TCL-script version of this same flow.
9. **Sources tab > right-click the `.bd` file > Create HDL Wrapper**
   ("Let Vivado manage wrapper and auto-update" is fine). This generates
   a plain-HDL top-level module around your block design, which is what
   actually gets synthesized. **Check:** in Sources, `<bd_name>_wrapper`
   must be shown in **bold** (it is the top module). If it isn't,
   right-click it > **Set as Top**. Otherwise Vivado tries to put the
   core's own ports on package pins and fails with "more pins than the
   device has".
10. **Flow Navigator > Generate Bitstream.** This runs synthesis,
    implementation, and bitstream generation in one go — expect several
    minutes. **Check the timing summary before trusting the result**: a
    bitstream that fails timing (negative WNS) still gets written, and
    will silently misbehave on the board. `build_bitstream.tcl` enforces
    this with a hard `exit 1` if WNS/WHS are negative — do the same
    manual check (**Open Implemented Design > Report Timing Summary**)
    yourself if you're doing this by hand in the GUI.

---

## 7. Getting the files the board needs

Two files, same base name, same folder:

- **The bitstream**: `<project>.runs/impl_1/<top>.bit`
- **The hardware handoff**:
  `<project>.gen/sources_1/bd/<bd_name>/hw_handoff/<bd_name>.hwh`. Vivado
  creates it when the block design is generated, so just copy it from there
  (File > Export Hardware gives an `.xsa` instead, which you don't need).
  The `.hwh` tells PYNQ's Python side what IP exists in the design and at
  what address, so `Overlay(...)` and register access work without you
  hand-typing addresses everywhere.

Rename both to the same base name (e.g. `myrfft.bit` / `myrfft.hwh`) in
the same folder — PYNQ requires this exact pairing.

---

## 8. Talking to it from Python

Once loaded (`Overlay("myrfft.bit")`), the register map from section 3
is just memory you read/write through the overlay's MMIO, at the base
address the Address Editor assigned in step 7 of section 6 (or read back
from `ol.ip_dict` at runtime, which is more robust than hardcoding it).
One frame:

1. Write 16 values to `IN[0..15]` (`base + 0x40 + 4*n`).
2. Write `1` to `CTRL` (`base + 0x00`).
3. Poll `STATUS` (`base + 0x04`) until bit 0 (`done`) is set.
4. Read `OUT[0..15]` (`base + 0x80 + 4*n`) back.
5. Check bit 2 (`err`) — if set, the core timed out; something's wrong
   upstream, not in the data.

`pynq/host/rfft16_sw.py` has the exact bit-accurate Python model to check
these raw ints against, and `pynq/host/rfft16_pynq.ipynb` shows this
whole sequence (plus the numpy comparison) already wired up — use it to
sanity-check your own register addresses once you have a build, before
assuming a mismatch is an RTL bug rather than an address typo.

---

## 9. Self-check checklist

- [ ] Wrapper simulates clean against your own testbench, bit-exact vs.
      the Python model, **before** opening Vivado's block design at all.
- [ ] In the block design, the wrapper shows up with one bundled `s_axi`
      interface pin, not ~20 loose scalar pins (confirms the naming
      convention in §4.1 was followed exactly).
- [ ] `Validate Design` is clean with no errors.
- [ ] Timing summary shows **both** WNS and WHS non-negative at your
      target clock — don't trust a bitstream otherwise.
- [ ] `.bit` and `.hwh` share the same base name, same folder.
- [ ] Reading the `ID` register (`0x0C`) first from Python gives back the
      constant you chose — confirms the address map and connectivity
      before testing any real data.
- [ ] One full frame round-trip matches `rfft16_sw.py`'s model exactly
      (not just "close" — bit-exact; any mismatch is a real bug).

If any of these fails, `pynq/rtl/rfft16_axil.v` and
`pynq/scripts/build_bitstream.tcl` are the known-working reference to diff
against.
