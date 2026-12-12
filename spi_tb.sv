// spi_tb
// jay cordaro
//
// Self-checking testbench for spi_slave: direct registers, bridge registers,
// APB burst writes/reads, byte order, partial writes, prefetch side effects,
// and the STATUS error flags. Parameterized like the DUT; the Makefile runs it
// in several configurations. Bridge checks are written in 32-bit words, so the
// same expectations hold for any payload (lane width).

`timescale 1ns / 100ps

// compare got against exp, report, and count failures in spi_tb.errors
`define CHECK(what, got, exp) \
	if ((got) !== (exp)) \
		begin errors++; $display("ERROR:   %-34s expected %0h, got %0h", what, exp, got); end \
	else \
		$display("Success: %-34s expected %0h, got %0h", what, exp, got)

module spi_tb #(
	parameter int ADDRSZ        = 7,
	parameter int PAYLOAD       = 8,
	parameter bit APB_BRIDGE    = 1'b1,
	parameter     PARTIAL_WRITE = "STROBE"
);

localparam int  HEADER      = ADDRSZ + 1;
localparam int  PKTSZ       = HEADER + PAYLOAD;
localparam int  LANES       = APB_BRIDGE ? 32 / PAYLOAD : 1;
localparam int  APB_TIMEOUT = 1000;    // > OVERRUN test's 500 wait cycles
localparam real T_HALF      = 55.0;    // SCLK half period, ns (~9 MHz)
localparam bit  DROP        = (PARTIAL_WRITE == "DROP");

typedef logic [ADDRSZ-1:0]  addr_t;
typedef logic [PAYLOAD-1:0] unit_t;

localparam addr_t BASE      = addr_t'(1) << (ADDRSZ - 1);
localparam addr_t A_PTR     = BASE;
localparam addr_t A_WIN     = BASE + addr_t'(4);
localparam addr_t A_CTRL    = BASE + addr_t'(8);
localparam addr_t A_STATUS  = BASE + addr_t'(9);
localparam addr_t A_VERSION = BASE + addr_t'(10);
// highest direct register address
localparam addr_t A_DIRECT_LAST = APB_BRIDGE ? BASE - addr_t'(1) : '1;

// STATUS bits
localparam unit_t S_BUSY = 1, S_APB_ERR = 2, S_UNDERRUN = 4,
                  S_OVERRUN = 8, S_PARTIAL = 16, S_TIMEOUT = 32;

logic        clk;
logic        reset_n;
logic        SCLK = 1'b0;
logic        SSB = 1'b1;
logic        MOSI = 1'b0;
wire         MISO;

unit_t       tx_d;
wire  [ADDRSZ-1:0]  reg_addr;
wire         addr_dv;
wire  [PAYLOAD-1:0] rx_d;
wire         rxdv;
wire         rw_out;

wire  [31:0] PADDR, PWDATA, PRDATA;
wire         PSEL, PENABLE, PWRITE, PREADY, PSLVERR;
wire  [3:0]  PSTRB;
wire  [2:0]  PPROT;

logic [15:0] wait_cycles = '0;
logic        hang = 1'b0;
logic [31:0] err_addr = 32'hFFFF_FFFF;
logic        clr_cnt = 1'b0;

int          errors = 0;
unit_t       tx_buf [0:63];   // units the master sends after the header
unit_t       rx_buf [0:63];   // units the master receives after the header
unit_t       rd;

// direct registers: tx_d is a combinational function of reg_addr
function automatic unit_t dval(input addr_t a);
	return unit_t'(32'h5A5A_5A5A ^ 32'(a));
endfunction

assign tx_d = dval(reg_addr);

spi_slave #(
	.pktsz         ( PKTSZ ),
	.header        ( HEADER ),
	.payload       ( PAYLOAD ),
	.addrsz        ( ADDRSZ ),
	.APB_BRIDGE    ( APB_BRIDGE ),
	.BIG_ENDIAN    ( 1'b1 ),
	.PARTIAL_WRITE ( PARTIAL_WRITE ),
	.APB_TIMEOUT   ( APB_TIMEOUT )
) dut (
	.clk      (clk),
	.reset_n  (reset_n),
	.SCLK     (SCLK),
	.SSB      (SSB),
	.MOSI     (MOSI),
	.MISO     (MISO),
	.tx_d     (tx_d),
	.reg_addr (reg_addr),
	.addr_dv  (addr_dv),
	.rx_d     (rx_d),
	.rxdv     (rxdv),
	.rw_out   (rw_out),
	.PADDR    (PADDR),
	.PSEL     (PSEL),
	.PENABLE  (PENABLE),
	.PWRITE   (PWRITE),
	.PWDATA   (PWDATA),
	.PSTRB    (PSTRB),
	.PPROT    (PPROT),
	.PRDATA   (PRDATA),
	.PREADY   (PREADY),
	.PSLVERR  (PSLVERR)
);

apb_slave_model apb (
	.clk         (clk),
	.reset_n     (reset_n),
	.PADDR       (PADDR),
	.PSEL        (PSEL),
	.PENABLE     (PENABLE),
	.PWRITE      (PWRITE),
	.PWDATA      (PWDATA),
	.PSTRB       (PSTRB),
	.PRDATA      (PRDATA),
	.PREADY      (PREADY),
	.PSLVERR     (PSLVERR),
	.wait_cycles (wait_cycles),
	.hang        (hang),
	.err_addr    (err_addr),
	.clr_cnt     (clr_cnt)
);

initial clk = 1'b0;
always #10 clk = ~clk;   // 50 MHz

// ---- monitors on the direct interface and the APB bus ----
int         rxdv_cnt, addr_dv_cnt, psel_cnt;
unit_t      rxdv_data;
logic       rxdv_rw;
addr_t      addr_dv_addr;
logic       pprot_bad;

always @(posedge rxdv or negedge reset_n)
	if (~reset_n) begin rxdv_cnt <= 0; rxdv_data <= '0; rxdv_rw <= 1'b0; end
	else begin rxdv_cnt <= rxdv_cnt + 1; rxdv_data <= rx_d; rxdv_rw <= rw_out; end

always @(posedge addr_dv or negedge reset_n)
	if (~reset_n) begin addr_dv_cnt <= 0; addr_dv_addr <= '0; end
	else begin addr_dv_cnt <= addr_dv_cnt + 1; addr_dv_addr <= reg_addr; end

always @(posedge PSEL or negedge reset_n)
	if (~reset_n) begin psel_cnt <= 0; pprot_bad <= 1'b0; end
	else begin psel_cnt <= psel_cnt + 1; if (PPROT !== 3'b000) pprot_bad <= 1'b1; end

// ---- SPI master (mode 0) ----
// sends the header {rw, a}, then n units from tx_buf; received units go to rx_buf
task automatic spi_frame(input logic rw, input addr_t a, input int n);
	logic [HEADER-1:0] hdr;
	hdr = {rw, a};
	SSB = 1'b0;
	#(T_HALF);
	for (int i = HEADER - 1; i >= 0; i--) begin
		SCLK = 1'b0;
		MOSI = hdr[i];
		#(T_HALF);
		SCLK = 1'b1;
		#(T_HALF);
	end
	for (int u = 0; u < n; u++) begin
		for (int i = PAYLOAD - 1; i >= 0; i--) begin
			SCLK = 1'b0;
			MOSI = tx_buf[u][i];
			#(T_HALF);
			SCLK = 1'b1;                 // master samples MISO on the rising edge
			rx_buf[u][i] = MISO;
			#(T_HALF);
		end
	end
	SCLK = 1'b0;
	#(T_HALF);
	SSB  = 1'b1;
	MOSI = 1'b0;
	#(4 * T_HALF);                       // gap between frames
endtask

task automatic wr_reg(input addr_t a, input unit_t d);
	tx_buf[0] = d;
	spi_frame(1'b0, a, 1);
endtask

task automatic rd_reg(input addr_t a, output unit_t d);
	spi_frame(1'b1, a, 1);
	d = rx_buf[0];
endtask

// lane k of a 32-bit word
function automatic unit_t lane_of(input logic [31:0] w, input int k, input logic be);
	return unit_t'(w >> ((be ? (LANES - 1 - k) : k) * PAYLOAD));
endfunction

// put a 32-bit word into tx_buf[at..at+LANES-1] in lane order
task automatic put_word(input int at, input logic [31:0] w, input logic be);
	for (int k = 0; k < LANES; k++)
		tx_buf[at + k] = lane_of(w, k, be);
endtask

// assemble a 32-bit word from rx_buf[at..at+LANES-1]
function automatic logic [31:0] get_word(input int at, input logic be);
	logic [31:0] w = '0;
	for (int k = 0; k < LANES; k++)
		w |= 32'(rx_buf[at + k]) << ((be ? (LANES - 1 - k) : k) * PAYLOAD);
	return w;
endfunction

task automatic set_ptr(input logic [31:0] p, input logic be);
	put_word(0, p, be);
	spi_frame(1'b0, A_PTR, LANES);
endtask

task automatic rd_ptr(output logic [31:0] p, input logic be);
	spi_frame(1'b1, A_PTR, LANES);
	p = get_word(0, be);
endtask

// poll STATUS until the APB side is idle
task automatic wait_idle();
	unit_t s;
	for (int i = 0; i < 200; i++) begin
		rd_reg(A_STATUS, s);
		if ((s & S_BUSY) == 0)
			return;
	end
	errors++;
	$display("ERROR:   wait_idle: bridge still busy");
endtask

task automatic clear_counts();
	@(negedge clk) clr_cnt = 1'b1;
	@(negedge clk) clr_cnt = 1'b0;
endtask

// word index into apb_slave_model.mem for byte address a
/* verilator lint_off UNUSEDSIGNAL */
function automatic [9:0] ix(input logic [31:0] a);
	return a[11:2];
endfunction
/* verilator lint_on UNUSEDSIGNAL */

// test pattern: word i of a burst holds bytes 4i+1 .. 4i+4
function automatic logic [31:0] pat(input int i);
	return {8'(4*i + 1), 8'(4*i + 2), 8'(4*i + 3), 8'(4*i + 4)};
endfunction

// ---- tests ----
logic [31:0] p;
int          n0, n1;
string       vcd;

initial begin
	if (!$value$plusargs("vcd=%s", vcd))
		vcd = "spi_tb.vcd";
	$dumpfile(vcd);
	$dumpvars(0, spi_tb);
	$display("<< spi_tb: addrsz=%0d payload=%0d APB_BRIDGE=%0d PARTIAL_WRITE=%s >>",
	         ADDRSZ, PAYLOAD, APB_BRIDGE, PARTIAL_WRITE);

	reset_n = 1'b1;
	#5  reset_n = 1'b0;                  // falling edge also resets the monitors
	#50 reset_n = 1'b1;
	#100;

	// ---------------------------------------------------------------
	$display("\n-- direct registers: one unit per frame --");
	n0 = rxdv_cnt;
	tx_buf[0] = unit_t'(32'hA5C3_96E1);
	tx_buf[1] = '1; tx_buf[2] = '1;            // 2 extra units
	spi_frame(1'b0, addr_t'(3), 3);
	`CHECK("direct write: rxdv pulses", rxdv_cnt - n0, 1);
	`CHECK("direct write: rx_d (extra units ignored)", rxdv_data, unit_t'(32'hA5C3_96E1));
	`CHECK("direct write: rx_d after frame", rx_d, unit_t'(32'hA5C3_96E1));
	`CHECK("direct write: reg_addr", addr_dv_addr, addr_t'(3));
	`CHECK("direct write: rw_out", rxdv_rw, 1'b0);

	n0 = addr_dv_cnt; n1 = rxdv_cnt;
	spi_frame(1'b1, addr_t'(5), 3);
	`CHECK("direct read: data = tx_d", rx_buf[0], dval(addr_t'(5)));
	`CHECK("direct read: extra unit 1 = 0", rx_buf[1], unit_t'(0));
	`CHECK("direct read: extra unit 2 = 0", rx_buf[2], unit_t'(0));
	`CHECK("direct read: addr_dv pulses", addr_dv_cnt - n0, 1);
	`CHECK("direct read: no rxdv", rxdv_cnt - n1, 0);
	spi_frame(1'b1, A_DIRECT_LAST, 1);
	`CHECK("direct read: highest direct address", rx_buf[0], dval(A_DIRECT_LAST));
	wr_reg(A_DIRECT_LAST, unit_t'(32'h1234_5678));
	`CHECK("direct write: highest direct address", rx_d, unit_t'(32'h1234_5678));

	if (APB_BRIDGE) begin
	// ---------------------------------------------------------------
	$display("\n-- bridge register reset values --");
	rd_reg(A_VERSION, rd);  `CHECK("VERSION", rd, unit_t'(1));
	rd_reg(A_CTRL, rd);     `CHECK("CTRL (BIG_ENDIAN=1, READ_AHEAD=1)", rd, unit_t'(3));
	rd_reg(A_STATUS, rd);   `CHECK("STATUS", rd, unit_t'(0));
	rd_reg(A_VERSION + addr_t'(1), rd);  `CHECK("reserved reads 0", rd, unit_t'(0));
	`CHECK("no APB traffic from direct/bridge regs", psel_cnt, 0);
	n0 = addr_dv_cnt; n1 = rxdv_cnt;
	wr_reg(A_STATUS, '0);
	`CHECK("bridge reg frame: no addr_dv/rxdv", (addr_dv_cnt - n0) + (rxdv_cnt - n1), 0);

	// ---------------------------------------------------------------
	$display("\n-- write 5 words at 0xDEADBEEF in one frame (big-endian) --");
	clear_counts();
	put_word(0, 32'hDEADBEEF, 1'b1);
	for (int i = 0; i < 5; i++) put_word(LANES * (i + 1), pat(i), 1'b1);
	spi_frame(1'b0, A_PTR, LANES * 6);
	wait_idle();
	for (int i = 0; i < 5; i++)
		`CHECK($sformatf("mem[0x%h]", 32'hDEADBEEC + 4*i), apb.mem[ix(32'hDEADBEEC + 4*i)], pat(i));
	`CHECK("one APB write per word", apb.wr_cnt[ix(32'hDEADBEEC)] + apb.wr_cnt[ix(32'hDEADBEFC)], 2);
	`CHECK("speculative read of 0xDEADBF00", apb.rd_cnt[ix(32'hDEADBF00)], 1);
	rd_ptr(p, 1'b1);
	`CHECK("PTR after burst (word-aligned)", p, 32'hDEADBF00);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS clean", rd, unit_t'(0));

	// ---------------------------------------------------------------
	$display("\n-- stream 4 words from 0xDEADBEEC --");
	clear_counts();
	set_ptr(32'hDEADBEEC, 1'b1);
	spi_frame(1'b1, A_WIN, LANES * 4);
	for (int i = 0; i < 4; i++)
		`CHECK($sformatf("stream word %0d", i), get_word(LANES * i, 1'b1), pat(i));
	wait_idle();
	`CHECK("each streamed word read once", apb.rd_cnt[ix(32'hDEADBEEC)] + apb.rd_cnt[ix(32'hDEADBEF8)], 2);
	`CHECK("speculative read of next word", apb.rd_cnt[ix(32'hDEADBEFC)], 1);
	`CHECK("word after that not read", apb.rd_cnt[ix(32'hDEADBF00)], 0);
	rd_ptr(p, 1'b1);
	`CHECK("PTR after stream", p, 32'hDEADBEFC);

	// ---------------------------------------------------------------
	$display("\n-- READ_AHEAD=0: single register read touches one word --");
	wr_reg(A_CTRL, unit_t'(1));
	clear_counts();
	set_ptr(32'hDEADBEF0, 1'b1);
	spi_frame(1'b1, A_WIN, LANES);
	`CHECK("single read", get_word(0, 1'b1), pat(1));
	wait_idle();
	`CHECK("target read once", apb.rd_cnt[ix(32'hDEADBEF0)], 1);
	`CHECK("next word not read", apb.rd_cnt[ix(32'hDEADBEF4)], 0);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS clean (no underrun)", rd, unit_t'(0));

	$display("\n-- READ_AHEAD=0: reading past one word underruns --");
	set_ptr(32'hDEADBEF0, 1'b1);
	spi_frame(1'b1, A_WIN, LANES * 2);
	`CHECK("word 0 valid", get_word(0, 1'b1), pat(1));
	`CHECK("word 1 reads as 0", get_word(LANES, 1'b1), 32'h0);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS UNDERRUN", rd, S_UNDERRUN);
	wr_reg(A_STATUS, S_UNDERRUN);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS cleared (W1C)", rd, unit_t'(0));
	`CHECK("next word still never read", apb.rd_cnt[ix(32'hDEADBEF4)], 0);
	wr_reg(A_CTRL, unit_t'(3));

	// ---------------------------------------------------------------
	$display("\n-- little-endian --");
	wr_reg(A_CTRL, unit_t'(2));                // BIG_ENDIAN=0, READ_AHEAD=1
	put_word(0, 32'h00000100, 1'b0);
	put_word(LANES, 32'h44332211, 1'b0);
	spi_frame(1'b0, A_PTR, LANES * 2);
	wait_idle();
	`CHECK("LE: mem[0x100]", apb.mem[ix(32'h100)], 32'h44332211);
	rd_ptr(p, 1'b0);
	`CHECK("LE: PTR readback", p, 32'h00000104);
	set_ptr(32'h00000100, 1'b0);
	spi_frame(1'b1, A_WIN, LANES);
	`CHECK("LE: window read", get_word(0, 1'b0), 32'h44332211);
	`CHECK("LE: first unit is the low lane", rx_buf[0], unit_t'(32'h44332211));
	wr_reg(A_CTRL, unit_t'(3));

	// ---------------------------------------------------------------
	if (LANES > 1) begin
		$display("\n-- partial writes (%s) --", PARTIAL_WRITE);
		put_word(0, 32'h200, 1'b1);
		put_word(LANES, 32'hAABBCCDD, 1'b1);
		spi_frame(1'b0, A_PTR, LANES * 2);
		wait_idle();
		`CHECK("setup mem[0x200]", apb.mem[ix(32'h200)], 32'hAABBCCDD);

		put_word(0, 32'h200, 1'b1);
		put_word(LANES, 32'h11223344, 1'b1);     // send only the upper half of it
		spi_frame(1'b0, A_PTR, LANES + LANES / 2);
		wait_idle();
		`CHECK("ends mid-word: mem[0x200]", apb.mem[ix(32'h200)], DROP ? 32'hAABBCCDD : 32'h1122CCDD);
		rd_ptr(p, 1'b1);
		`CHECK("ends mid-word: PTR", p, DROP ? 32'h200 : 32'h204);
		rd_reg(A_STATUS, rd);   `CHECK("STATUS PARTIAL", rd, S_PARTIAL);
		wr_reg(A_STATUS, S_PARTIAL);

		set_ptr(32'h200, 1'b1);
		put_word(0, 32'h11223344, 1'b1);
		for (int k = 0; k < LANES / 2; k++)      // send only the lower half, from mid-window
			tx_buf[k] = tx_buf[LANES / 2 + k];
		spi_frame(1'b0, A_WIN + addr_t'(LANES / 2), LANES / 2);
		wait_idle();
		`CHECK("starts mid-word: mem[0x200]", apb.mem[ix(32'h200)], DROP ? 32'hAABBCCDD : 32'h11223344);
		rd_reg(A_STATUS, rd);   `CHECK("STATUS PARTIAL", rd, S_PARTIAL);
		wr_reg(A_STATUS, S_PARTIAL);
	end

	// ---------------------------------------------------------------
	$display("\n-- PSLVERR --");
	err_addr = 32'h300;
	put_word(0, 32'h300, 1'b1);
	put_word(LANES, 32'h12345678, 1'b1);
	spi_frame(1'b0, A_PTR, LANES * 2);
	wait_idle();
	rd_reg(A_STATUS, rd);   `CHECK("STATUS APB_ERR", rd, S_APB_ERR);
	wr_reg(A_STATUS, S_APB_ERR);
	err_addr = 32'hFFFF_FFFF;

	// ---------------------------------------------------------------
	$display("\n-- OVERRUN: slow APB, 3 words back to back --");
	wait_cycles = 16'd500;                    // 10 us per access, > 2 word times
	put_word(0, 32'h400, 1'b1);
	put_word(LANES * 1, 32'h0A0A0A0A, 1'b1);
	put_word(LANES * 2, 32'h0B0B0B0B, 1'b1);
	put_word(LANES * 3, 32'h0C0C0C0C, 1'b1);
	spi_frame(1'b0, A_PTR, LANES * 4);
	wait_idle();
	wait_cycles = '0;
	`CHECK("word 0 written", apb.mem[ix(32'h400)], 32'h0A0A0A0A);
	`CHECK("word 1 written (queued)", apb.mem[ix(32'h404)], 32'h0B0B0B0B);
	`CHECK("word 2 dropped", apb.mem[ix(32'h408)], 32'h0);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS OVERRUN", rd, S_OVERRUN);
	wr_reg(A_STATUS, S_OVERRUN);

	// ---------------------------------------------------------------
	$display("\n-- TIMEOUT: PREADY held low --");
	hang = 1'b1;
	put_word(0, 32'h500, 1'b1);
	put_word(LANES, 32'hCAFEF00D, 1'b1);
	spi_frame(1'b0, A_PTR, LANES * 2);
	#(APB_TIMEOUT * 20 + 200);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS BUSY|TIMEOUT while hung", rd, S_BUSY | S_TIMEOUT);
	hang = 1'b0;
	wait_idle();
	rd_reg(A_STATUS, rd);   `CHECK("STATUS TIMEOUT stays set", rd, S_TIMEOUT);
	`CHECK("write completed after release", apb.mem[ix(32'h500)], 32'hCAFEF00D);
	wr_reg(A_STATUS, S_TIMEOUT);
	rd_reg(A_STATUS, rd);   `CHECK("STATUS cleared", rd, unit_t'(0));
	end
	else begin
	// ---------------------------------------------------------------
	$display("\n-- no bridge: whole address space is direct --");
	spi_frame(1'b1, BASE, 1);
	`CHECK("direct read at old bridge base", rx_buf[0], dval(BASE));
	`CHECK("no APB traffic", psel_cnt, 0);
	end

	// ---------------------------------------------------------------
	`CHECK("PPROT always 0", pprot_bad, 1'b0);

	#200;
	$display("\n%0t << Simulation complete >>", $time);
	if (errors != 0)
		$fatal(1, "TEST FAILED: %0d check(s) failed", errors);
	$display("TEST PASSED");
	$finish;
end

endmodule
