# spi_slave_simple
Simple SystemVerilog implementation of SPI Slave

## Overview

SPI slave (mode 0: CPOL=0, CPHA=0) for register access. Every frame starts with
a header, the R/W bit (`1` = read) followed by an `addrsz`-bit SPI address.
Data units of `payload` bits follow while SSB stays low. Both widths are
parameters; the defaults are a 7-bit address and 8-bit units.

With the defaults:

- **0x00–0x3F: direct registers.** Served by the user interface
  (`reg_addr`/`rx_d`/`tx_d`), one unit per frame.
- **0x40–0x4A: APB burst bridge.** An APB4 requester reaches a 32-bit
  address space through a pointer and an auto-incrementing data window, with
  control and status registers. Set `APB_BRIDGE = 0` to remove it and make
  every address a direct register.

See [Register Map and APB Burst Bridge](#register-map-and-apb-burst-bridge) for
the full specification.

## Interface Ports

### spi_slave.sv

| Name | Dir | Width | Description |
|---|---|---|---|
| `clk` | In | 1 | System clock, also APB `PCLK`. SCLK, SSB and MOSI are oversampled: `clk` must be at least 5× SCLK (8× recommended). |
| `reset_n` | In | 1 | Asynchronous reset, active low. Also APB `PRESETn`. |
| `SCLK` | In | 1 | SPI serial clock |
| `SSB` | In | 1 | SPI select, active low |
| `MOSI` | In | 1 | Master out, slave in |
| `MISO` | Out | 1 | Master in, slave out. Driven 0 when not sending. |
| `tx_d` | In | `payload` | Read data for direct register `reg_addr`. Loaded on the clk edge where `addr_dv` rises, so it must be driven combinationally from `reg_addr` (e.g. a register-file mux). |
| `reg_addr` | Out | `addrsz` | Direct register address |
| `addr_dv` | Out | 1 | `reg_addr` valid. High from just after the header until SSB rises, for direct-register frames only. |
| `rx_d` | Out | `payload` | Write data for direct register `reg_addr` |
| `rxdv` | Out | 1 | `rx_d` valid. High from the end of the data unit until SSB rises, for direct-register write frames only. |
| `rw_out` | Out | 1 | R/W bit of the current frame: 1 = read, 0 = write |
| `PADDR` | Out | 32 | APB address, always word-aligned |
| `PSEL`, `PENABLE`, `PWRITE` | Out | 1 | APB control |
| `PWDATA` | Out | 32 | APB write data |
| `PSTRB` | Out | 4 | APB write strobes |
| `PPROT` | Out | 3 | Always `3'b000` |
| `PRDATA` | In | 32 | APB read data |
| `PREADY`, `PSLVERR` | In | 1 | APB response |

With `APB_BRIDGE = 0`, the APB outputs stay at 0; tie `PRDATA`, `PREADY` and
`PSLVERR` to 0.

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `addrsz` | 7 | SPI address bits |
| `payload` | 8 | Data unit width: the direct registers' width, and the bridge's lane width. 1–32; with the bridge, 8, 16 or 32. |
| `header` | 8 | Header bits. Must equal `addrsz + 1`. |
| `pktsz` | 16 | Bits in a direct-register frame. Must equal `header + payload`. |
| `APB_BRIDGE` | 1 | 1 = APB burst bridge in the top half of the address space (needs `addrsz` ≥ 5). 0 = no bridge, all addresses direct. |
| `BIG_ENDIAN` | 1 | Reset value of `CTRL.BIG_ENDIAN` |
| `PARTIAL_WRITE` | `"STROBE"` | `"STROBE"` or `"DROP"`, see Partial writes |
| `APB_TIMEOUT` | 1024 | `PREADY` timeout in clk cycles, 0 = off |

## Register Map and APB Burst Bridge

The SPI address space is split in half. The lower half (address MSB = 0) holds
*direct registers*, served by the user interface (`reg_addr`/`rx_d`/`tx_d`).
The upper half holds an *APB burst bridge* that reaches a 32-bit APB4 address
space through a pointer and a data window.

Addresses below are for the defaults (`addrsz = 7`, `payload = 8`). In general:

- **Where the bridge sits:** its registers start at `BASE = 2^(addrsz-1)`, at
  fixed offsets: `PTR` +0, `WINDOW` +4, `CTRL` +8, `STATUS` +9, `VERSION` +0xA.
- **Lanes:** a 32-bit word is `LANES = 32 / payload` units, so `PTR` and
  `WINDOW` are each `LANES` addresses long: 4 for 8-bit units, 2 for 16-bit,
  1 for 32-bit.
- **Examples:** with `addrsz = 8, payload = 16`, `PTR` is 0x80–0x81, `WINDOW`
  0x84–0x85 and `CTRL` 0x88. `CTRL`, `STATUS` and `VERSION` are `payload` bits
  wide, zero-extended.

### Frame format

Every frame starts with a `header`-bit header: R/W bit (`1` = read), then the
`addrsz`-bit SPI address, MSB first. Data units of `payload` bits follow, MSB
first, for as long as SSB stays low. "Unit" below means one `payload`-bit data
unit, which is a byte with the defaults.

| Region | Bytes per frame |
|---|---|
| Direct registers, `CTRL`, `STATUS`, `VERSION` | Exactly **one** unit. SSB must toggle for every access. Extra units are ignored: writes are discarded and reads return 0. |
| `PTR`, `WINDOW` | Any number (a *burst*). The SPI address advances by one per unit, except that the last `WINDOW` address (0x47) wraps back to the first (0x44). |

Because the last `PTR` address (0x43) continues into the window (0x44), a single
write frame can set the pointer and then stream data: header W 0x40, 4 pointer
bytes, then N data bytes.

### Register map

| Addr | Name | Access | Description |
|---|---|---|---|
| 0x00–0x3F | direct | R/W | User registers on the direct interface. One unit per frame. `addr_dv`/`rxdv` are only asserted for frames in this range. |
| 0x40–0x43 | `PTR` | R/W, burst | 32-bit byte address of the next APB access. Bits [1:0] are not stored and read back as 0, so accesses are always word-aligned. |
| 0x44–0x47 | `WINDOW` | R/W, burst | Data window onto the 32-bit APB word at `PTR`. |
| 0x48 | `CTRL` | R/W | bit 0 `BIG_ENDIAN`: reset value = parameter `BIG_ENDIAN`<br>bit 1 `READ_AHEAD`: reset value 1<br>other bits reserved, read as 0 |
| 0x49 | `STATUS` | R, W1C | bit 0 `BUSY`: APB access in progress (read-only)<br>bit 1 `APB_ERR`: `PSLVERR` returned<br>bit 2 `UNDERRUN`: window read data not ready in time<br>bit 3 `OVERRUN`: window write word dropped because the write queue was full<br>bit 4 `PARTIAL`: write burst ended partway through a word<br>bit 5 `TIMEOUT`: `PREADY` not returned within `APB_TIMEOUT` clocks<br>Bits 1–5 stay set until cleared by writing 1 to them. |
| 0x4A | `VERSION` | R | Bridge revision, constant (0x01). |
| 0x4B–0x7F | reserved | | Reads return 0x00; writes are ignored. |

### Byte order

`PTR` unit at 0x40+*k* and `WINDOW` unit at 0x44+*k* are *lane k*. With
`BIG_ENDIAN = 1`, lane 0 is the most significant unit; with 0, the least.

| `BIG_ENDIAN` | `payload` = 8 | `payload` = 16 |
|---|---|---|
| 1 (default) | pointer 0xDEADBEEF is sent `DE AD BE EF` | sent `DEAD BEEF` |
| 0 | sent `EF BE AD DE` | sent `BEEF DEAD` |

### APB accesses

- The bridge is an APB4 requester with one transfer at a time: `PADDR`,
  `PSEL`, `PENABLE`, `PWRITE`, `PWDATA`, `PSTRB`, `PPROT` (driven `3'b000`),
  `PRDATA`, `PREADY`, `PSLVERR`. `PCLK` is `clk`, and `PRESETn` is `reset_n`.
- `PADDR = {PTR[31:2], 2'b00}`. After each word access, `PTR` advances by 4,
  wrapping from 0xFFFFFFFC to 0.
- **Writes:** after the last lane of a window word arrives, the bridge queues one APB
  write with `PSTRB = 4'b1111`. One write can be in progress and one waiting.
  If a word completes while both are taken, it is dropped (`PTR` still advances)
  and `OVERRUN` is set. Queued writes go out before prefetch reads.
- **Partial writes:** if a write burst ends partway through a word (SSB rises
  before the last lane), or starts partway through one (header at a window
  address other than lane 0), then:
  - `PARTIAL_WRITE = "STROBE"` (default): one APB write with `PSTRB` set only
    for the lanes received, then `PTR` advances by 4.
  - `PARTIAL_WRITE = "DROP"`: no APB write, and `PTR` does not advance.

  Either way, `PARTIAL` is set. Targets that ignore `PSTRB` write all 4 bytes,
  so use `DROP` if any target behind the bridge is APB3 or ignores strobes.

### Read prefetch and its side effects

To get window data onto MISO without stalling SCLK, the bridge reads APB
**before the host asks for the data**:

1. **When a frame that wrote `PTR` ends** (SSB rises) without continuing into
   the window, the bridge reads the word at `PTR`. This happens even if the host
   set the pointer in order to *write*.
2. **With `READ_AHEAD = 1`** (default):
   - as soon as a word starts shifting out on MISO, the bridge reads the next word (`PTR` + 4);
   - when a window *write* burst ends, the bridge reads the word at the new `PTR`.
3. **With `READ_AHEAD = 0`**, only step 1 happens. A read of one word or less
   touches exactly the register `PTR` names. Clocking past one word underruns.

> ⚠️ **Disclosure:** reads in steps 1 and 2 are speculative. Registers with read
> side effects, such as clear-on-read status or FIFO pop data registers, can
> lose data when they are prefetched but never read by the host. To read such a
> register on its own, set `READ_AHEAD = 0`, write `PTR`, then read one word. A
> pointer write still reads its target once (step 1), so a side-effect register
> that you only write is still read once when the pointer is set.

A window word is *claimed* (`PTR` advances and, with `READ_AHEAD = 1`, the
next word is fetched) when the host clocks the first bit of the word's first
unit. A read frame that ends before that leaves `PTR` and the prefetched word
untouched. A read frame that ends partway through a word discards the rest of
that word, and `PTR` already points at the next one.

If window data is needed before its APB read has completed, the units read
as 0 and `UNDERRUN` is set. On `PSLVERR`, `APB_ERR` is set: the write is
lost, or the read data is undefined.

**Timing budget:**
- **First word of a read:** the APB read must finish between the end of the
  `PTR` frame and the first data bit of the read frame, which is at least 8 SCLK
  (the read header) plus the gap between frames.
- **Streaming:** each read and each write has 32 SCLK (one word time).

### APB timeout

APB does not allow a requester to abandon a transfer once `PENABLE` is high.
When `PREADY` has not returned after `APB_TIMEOUT` clocks, the bridge sets
`TIMEOUT` and keeps waiting. Window accesses then underrun or overrun until the
transfer completes. The host can see `BUSY` and `TIMEOUT` and decide to reset
the system. `APB_TIMEOUT = 0` disables the check.

### Example sequences (defaults: `addrsz = 7`, `payload = 8`, `BIG_ENDIAN = 1`)

**Write 20 bytes starting at 0xDEADBEEF:** one frame.
```
W 0x40 | DE AD BE EF | d0 .. d19
```
- 5 APB writes, to 0xDEADBEEC, 0xDEADBEF0, 0xDEADBEF4, 0xDEADBEF8 and 0xDEADBEFC.
- `PTR` ends at 0xDEADBF00.
- With `READ_AHEAD = 1`, 0xDEADBF00 is then prefetched.

**Read one register at 0x00001000, touching nothing else:**
```
W 0x48 | 01            ; BIG_ENDIAN=1, READ_AHEAD=0
W 0x40 | 00 00 10 00   ; SSB rises -> APB read of 0x1000
R 0x44 | b0 b1 b2 b3
```

**Stream 64 bytes from 0x00002000:**
```
W 0x40 | 00 00 20 00
R 0x44 | b0 .. b63
```
- Reads 0x2000 to 0x203C.
- With `READ_AHEAD = 1` (default), also reads 0x2040 speculatively.

## Verification and Test

```
make lint    # Verilator -Wall on the RTL and the testbench
make sim     # Icarus Verilog, in every configuration below
make waves   # open the default configuration's VCD in gtkwave or surfer
```

`spi_tb.sv` is self-checking and exits with an error if any check fails. It is
parameterized like the DUT, and `make sim` runs it in five configurations:

| Config | `addrsz` | `payload` | Bridge | Notes |
|---|---|---|---|---|
| `a7p8_strobe` | 7 | 8 | yes | defaults |
| `a7p8_drop` | 7 | 8 | yes | `PARTIAL_WRITE = "DROP"` |
| `a8p16` | 8 | 16 | yes | bridge at 0x80, 2 lanes |
| `a6p32` | 6 | 32 | yes | bridge at 0x20, 1 lane (no partial words) |
| `a5p12_direct` | 5 | 12 | no | direct registers only |

`make lint` also lints the RTL with each of these parameter sets. The testbench
drives the SPI side as a mode-0 master at about 9 MHz (`clk` = 50 MHz), and
`apb_slave_model.sv` provides APB registers with configurable wait states,
`PSLVERR` and a stuck `PREADY`. It counts reads and writes per word so tests
can check exactly which registers were touched. Covered:

- reset values; direct register reads and writes, including extra units
- the 5-word write at 0xDEADBEEF; streaming reads; single reads with `READ_AHEAD = 0`
- little-endian mode; partial writes at the end and the start of a word
- `UNDERRUN`, `OVERRUN`, `APB_ERR` and `TIMEOUT`, and clearing them (W1C)

Checked with Verilator 5.054 and Icarus Verilog 13.0. The original 16-bit design
was also simulated with ModelSim - Intel FPGA Starter Edition 2020.1.

## Target devices

The RTL is plain SystemVerilog with no vendor primitives or IP: one clock,
asynchronous active-low reset, flip-flops and logic only. The intended target is
the Efinix Titanium family; Intel MAX 10 and other FPGAs should also work.
Parameter errors are reported at elaboration (`$fatal` in a generate `if`), so a
bad parameter set stops synthesis as well as simulation.

Not yet synthesized with Efinity; check the elaboration-time parameter checks and
the `PARTIAL_WRITE` string parameter there first.

## Validation 
  
  The original 16-bit design (before the APB bridge) was tested on an Intel MAX 10 FPGA 10M50 Evaluation Kit Board with a Raspberry Pi acting as SPI Host. See validation directory. The APB bridge has not yet been run on hardware. 
