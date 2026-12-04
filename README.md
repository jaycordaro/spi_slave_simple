# spi_slave_simple
Simple SystemVerilog implementation of SPI Slave

## Configuration
  The MSB on MOSI is the Read/Write bit (WR).  
    Write = 0, Read = 1
  
  This is followed by an address field of parametrized length, followed by a data field of parameterized length which is on MOSI if RW was 0, or returned from the target on MISO
  if RW bit was 1.  

  The packetsize, header, and payload size are parameteters which can be changed.  Defaults:
  
  	parameter int pktsz = 16,  //  size of SPI packet
	parameter int header = 8,  // size of header
	parameter int payload = 8, // size of payload
	parameter int addrsz = 7   // size of SPI Address Space


Interface Ports
-------------

### spi_slave.sv
<table>
    <tr>
      <td>Name</td> 
      <td>Type</td>
      <td>Width</td>
      <td>Description</td>
    </tr>
  <tr>
    <td>clk</td>
    <td>Input</td>
    <td>1</td>
    <td>System Clock.  SCLK is oversampled.  clk must be > 4x SCLK.</td>
  </tr>
    <tr>
    <td>reset_n</td>
    <td>Input</td>
    <td>1</td>
    <td>asynchronous reset (active low)</td>
  </tr>
     <tr>
    <td>SCLK</td>
    <td>Input</td>
    <td>1</td>
    <td>Serial Clock Input for SPI</td>
  </tr>
    <tr>
    <td>SSB</td>
    <td>Input</td>
    <td>1</td>
    <td>SPI Select</td>
  </tr>
      <tr>
    <td>MOSI</td>
    <td>Input</td>
    <td>1</td>
    <td>Master Out Slave In</td>
  </tr>
        <tr>
    <td>MISO</td>
    <td>Output</td>
    <td>1</td>
    <td>Master In Slave Out</td>
  </tr>
	<tr>
		<td>tx_d</td>
		<td>Input</td>
		<td>payload </td>
		<td>Data to transmit to host on MISO.  Parameter. Default is 8 bits.  On a read, tx_d is loaded on the clk edge where addr_dv rises, so it must be driven combinationally from addr (e.g. a register-file mux) and be valid by then.</td>
	</tr>
	<tr>
		<td>addr</td>
		<td>Output</td>
		<td>addrsz</td>
		<td>register/memory for controller to access.  Parameter.  Default is 7 bits</td>
	</tr>
	<tr>
		<td>addr_dv</td>
		<td>Output</td>
		<td>1</td>
		<td>Signals when address is valid</td>
	</tr>
	<tr>
		<td>rx_d</td>
		<td>Output</td>
		<td>payload</td>
		<td>Data bits received from host during payload part of SPI frame.  Parameter, 8 bits default.</td>
	</tr>
	<tr>
		<td>rx_dv</td>
		<td>Output</td>
		<td>1</td>
		<td>Signals when rx_d is valid.</td>
	</tr>
	<tr>
		<td>rw_out</td>
		<td>Output</td>
		<td>1</td>
		<td><pre>Read/Write Out.  Signals whether frame is a read transaction or write transaction.  
	<b>RW == 0</b> means this block determined 1st bit (RW) was zero; 
	Write data on MOSI from Host (master) to Target (slave) at address <addr>.
	<b>RW== 1</b> means send data on MISO from target at <addr> to host </pre></td>
	</tr>
</table>

## Register Map and APB Burst Bridge (planned)

> **Status: specification for review. Not implemented yet.** The port list
> above describes the current RTL.

The SPI address space (7 bits, 0x00–0x7F) is split between *direct registers*,
served by the byte-wide user interface (`reg_addr`/`rx_d`/`tx_d`), and an
*APB burst bridge* that reaches a 32-bit APB4 address space through a pointer
and a data window.

### Frame format

Every frame starts with an 8-bit header: R/W bit (`1` = read), then the 7-bit
SPI address, MSB first. Data bytes follow, MSB first, for as long as SSB stays low.

| Region | Bytes per frame |
|---|---|
| Direct registers, `CTRL`, `STATUS`, `VERSION` | Exactly **one**. SSB must toggle for every access. Extra bytes are ignored: writes are discarded and reads return 0x00. |
| `PTR`, `WINDOW` | Any number (a *burst*). The SPI address advances by one per byte, except that 0x47 wraps back to 0x44. |

Because 0x43 continues into 0x44, a single write frame can set the pointer and
then stream data: header W 0x40, 4 pointer bytes, then N data bytes.

### Register map

| Addr | Name | Access | Description |
|---|---|---|---|
| 0x00–0x3F | direct | R/W | User registers on the direct interface. One byte per frame. `addr_dv`/`rxdv` are only asserted for frames in this range. |
| 0x40–0x43 | `PTR` | R/W, burst | 32-bit byte address of the next APB access. Bits [1:0] are not stored and read back as 0, so accesses are always word-aligned. |
| 0x44–0x47 | `WINDOW` | R/W, burst | 4-byte data window onto the APB word at `PTR`. |
| 0x48 | `CTRL` | R/W | bit 0 `BIG_ENDIAN`: reset value = parameter `BIG_ENDIAN`<br>bit 1 `READ_AHEAD`: reset value 1<br>other bits reserved, read as 0 |
| 0x49 | `STATUS` | R, W1C | bit 0 `BUSY`: APB access in progress (read-only)<br>bit 1 `APB_ERR`: `PSLVERR` returned<br>bit 2 `UNDERRUN`: window read data not ready in time<br>bit 3 `OVERRUN`: window word completed while the previous APB write was still busy<br>bit 4 `PARTIAL`: write burst ended partway through a word<br>bit 5 `TIMEOUT`: `PREADY` not returned within `APB_TIMEOUT` clocks<br>Bits 1–5 stay set until cleared by writing 1 to them. |
| 0x4A | `VERSION` | R | Bridge revision, constant (0x01). |
| 0x4B–0x7F | reserved | | Reads return 0x00; writes are ignored. |

### Byte order

`PTR` byte 0x40+*k* and `WINDOW` byte 0x44+*k* are *lane k*.

| `BIG_ENDIAN` | Lane 0 | Lane 3 | Example: pointer 0xDEADBEEF written as |
|---|---|---|---|
| 1 (default) | bits 31:24 | bits 7:0 | `DE AD BE EF` |
| 0 | bits 7:0 | bits 31:24 | `EF BE AD DE` |

### APB accesses

- The bridge is an APB4 requester with one transfer at a time: `PADDR`,
  `PSEL`, `PENABLE`, `PWRITE`, `PWDATA`, `PSTRB`, `PPROT` (driven `3'b000`),
  `PRDATA`, `PREADY`, `PSLVERR`. `PCLK` is `clk`, and `PRESETn` is `reset_n`.
- `PADDR = {PTR[31:2], 2'b00}`. After each word access, `PTR` advances by 4,
  wrapping from 0xFFFFFFFC to 0.
- **Writes:** after lane 3 of a window word arrives, the bridge issues one APB
  write with `PSTRB = 4'b1111`. If the previous write is still in progress when
  the next word completes, the new word is dropped and `OVERRUN` is set.
- **Partial writes:** if a write burst ends partway through a word (SSB rises
  after lane 0–2), or starts partway through one (header 0x45–0x47), then:
  - `PARTIAL_WRITE = "STROBE"` (default): one APB write with `PSTRB` set only
    for the lanes received, then `PTR` advances by 4.
  - `PARTIAL_WRITE = "DROP"`: no APB write, and `PTR` does not advance.

  Either way, `PARTIAL` is set. Targets that ignore `PSTRB` write all 4 bytes,
  so use `DROP` if any target behind the bridge is APB3 or ignores strobes.

### Read prefetch and its side effects

To get window data onto MISO without stalling SCLK, the bridge reads APB
**before the host asks for the data**:

1. **When a frame that wrote `PTR` ends** (SSB rises), the bridge reads the word
   at `PTR`. This happens even if the host set the pointer in order to *write*.
2. **With `READ_AHEAD = 1`** (default):
   - as soon as a word starts shifting out on MISO, the bridge reads the next word (`PTR` + 4);
   - when a window *write* burst ends, the bridge reads the word at the new `PTR`.
3. **With `READ_AHEAD = 0`**, only step 1 happens. A read of 4 bytes or fewer touches
   exactly the register `PTR` names. Clocking past the 4th byte underruns.

> ⚠️ **Disclosure:** reads in steps 1 and 2 are speculative. Registers with read
> side effects, such as clear-on-read status or FIFO pop data registers, can
> lose data when they are prefetched but never read by the host. To read such a
> register on its own, set `READ_AHEAD = 0`, write `PTR`, then read 4 bytes. A
> pointer write still reads its target once (step 1), so a side-effect register
> that you only write is still read once when the pointer is set.

If window data is needed before its APB read has completed, the bytes read
as 0x00 and `UNDERRUN` is set. On `PSLVERR`, `APB_ERR` is set: the write is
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

### Parameters (new)

| Parameter | Default | Meaning |
|---|---|---|
| `BIG_ENDIAN` | 1 | Reset value of `CTRL.BIG_ENDIAN` |
| `PARTIAL_WRITE` | `"STROBE"` | `"STROBE"` or `"DROP"`, see Partial writes |
| `APB_TIMEOUT` | 1024 | `PREADY` timeout in clk cycles, 0 = off |

### Example sequences (`BIG_ENDIAN = 1`)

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

Simulation -- testbench checked using ModelSim - INTEL FPGA STARTER EDITION 2020.1
Revision: 2020.02

## Validation 
  
  this design was tested on an Intel MAX 10 FPGA 10M50 Evaluation Kit Board with a Raspberry Pi acting as SPI Host. See validation directory. 
