/* BSD 2-Clause License
	Copyright (c) 2020, 2021, 2023 Jay Cordaro
	All rights reserved.
	Redistribution and use in source and binary forms, with or without
	modification, are permitted provided that the following conditions are met:
	1. Redistributions of source code must retain the above copyright notice, this
	   list of conditions and the following disclaimer.
	2. Redistributions in binary form must reproduce the above copyright notice,
	   this list of conditions and the following disclaimer in the documentation
	   and/or other materials provided with the distribution.
	THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
	AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
	IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
	DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
	FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
	DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
	SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
	CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
	OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
	OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE. 
*/
`timescale 1ns / 100ps
`default_nettype none

// SPI slave (mode 0) with direct registers and an optional APB4 burst bridge.
//
// Frame: header (R/W bit + addrsz-bit address), then payload-bit data units,
// MSB first, while SSB is low.
//
// SPI address map (with the default addrsz = 7, payload = 8):
//   0x00-0x3F  direct registers on reg_addr/rx_d/tx_d, one unit per frame
//   0x40-0x43  PTR     32-bit word-aligned APB byte address (burst)
//   0x44-0x47  WINDOW  data window onto the APB word at PTR (burst, wraps)
//   0x48       CTRL    bit0 BIG_ENDIAN, bit1 READ_AHEAD
//   0x49       STATUS  bit0 BUSY, bit1 APB_ERR, bit2 UNDERRUN, bit3 OVERRUN,
//                      bit4 PARTIAL, bit5 TIMEOUT (bits 1-5 sticky, write 1 to clear)
//   0x4A       VERSION
// In general the bridge occupies the top half of the address space (address
// MSB = 1) at these offsets, and PTR/WINDOW are 32/payload units long.
// With APB_BRIDGE = 0 every address is a direct register.
// See README.md for the full specification.

module spi_slave
	#(
		parameter int pktsz   = 16,  // bits in a direct-register frame: header + payload
		parameter int header  = 8,   // header bits: R/W bit + addrsz address bits
		parameter int payload = 8,   // data unit width: direct registers and bridge lanes
		parameter int addrsz  = 7,   // SPI address bits
		parameter bit APB_BRIDGE    = 1'b1,      // 0 = no bridge, all addresses direct
		parameter bit BIG_ENDIAN    = 1'b1,      // reset value of CTRL.BIG_ENDIAN
		parameter     PARTIAL_WRITE = "STROBE",  // "STROBE" or "DROP"
		parameter int APB_TIMEOUT   = 1024       // PREADY timeout in clk cycles, 0 = off
	)
	(
		input  wire                clk,      // system clock, also APB PCLK
		input  wire                reset_n,  // asynchronous reset (active low), also APB PRESETn
		// SPI
		input  wire                SCLK,
		input  wire                SSB,
		input  wire                MOSI,
		output logic               MISO,
		// direct register interface
		input  wire  [payload-1:0] tx_d,      /* read data for reg_addr. Must be valid (combinationally
		                                         from reg_addr) on the clk cycle addr_dv rises; it is
		                                         loaded on that edge. */
		output logic [addrsz-1:0]  reg_addr,  // direct register address
		output logic               addr_dv,   // reg_addr valid (direct frames only)
		output logic [payload-1:0] rx_d,      // write data from master
		output logic               rxdv,      // rx_d valid (direct write frames only)
		output logic               rw_out,    // 1 = read frame, 0 = write frame
		// APB4 requester (tie PRDATA/PREADY/PSLVERR to 0 when APB_BRIDGE = 0)
		output logic [31:0]        PADDR,
		output logic               PSEL,
		output logic               PENABLE,
		output logic               PWRITE,
		output logic [31:0]        PWDATA,
		output logic [3:0]         PSTRB,
		output logic [2:0]         PPROT,
		input  wire  [31:0]        PRDATA,
		input  wire                PREADY,
		input  wire                PSLVERR
	);

typedef logic [addrsz-1:0]  addr_t;
typedef logic [payload-1:0] unit_t;

localparam int    LANES     = 32 / payload;    // units per 32-bit word (bridge)
localparam addr_t BASE      = addr_t'(1) << (addrsz - 1);
localparam addr_t A_PTR     = BASE;
localparam addr_t A_WIN     = BASE + addr_t'(4);
localparam addr_t A_CTRL    = BASE + addr_t'(8);
localparam addr_t A_STATUS  = BASE + addr_t'(9);
localparam addr_t A_VERSION = BASE + addr_t'(10);
localparam logic [7:0] VERSION = 8'h01;

localparam bit PARTIAL_STROBE = (PARTIAL_WRITE == "STROBE");

// Parameter checks at elaboration (SystemVerilog elaboration system tasks), so
// a bad parameter set stops synthesis as well as simulation.
if (header != addrsz + 1) begin : chk_header
	$fatal(1, "spi_slave: header must be addrsz + 1");
end
if (pktsz != header + payload) begin : chk_pktsz
	$fatal(1, "spi_slave: pktsz must be header + payload");
end
if (payload < 1 || payload > 32) begin : chk_payload
	$fatal(1, "spi_slave: payload must be 1..32");
end
if (APB_BRIDGE && payload != 8 && payload != 16 && payload != 32) begin : chk_bridge_payload
	$fatal(1, "spi_slave: with APB_BRIDGE, payload must be 8, 16 or 32");
end
if (APB_BRIDGE && addrsz < 5) begin : chk_bridge_addrsz
	$fatal(1, "spi_slave: with APB_BRIDGE, addrsz must be at least 5");
end
if (PARTIAL_WRITE != "STROBE" && PARTIAL_WRITE != "DROP") begin : chk_partial
	$fatal(1, "spi_slave: PARTIAL_WRITE must be \"STROBE\" or \"DROP\"");
end

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------
function automatic logic is_direct(input addr_t a);
	return !APB_BRIDGE || a < BASE;
endfunction

function automatic logic is_ptr(input addr_t a);
	return APB_BRIDGE && a >= A_PTR && a < A_PTR + addr_t'(LANES);
endfunction

function automatic logic is_win(input addr_t a);
	return APB_BRIDGE && a >= A_WIN && a < A_WIN + addr_t'(LANES);
endfunction

// SPI address of the next unit in a burst
function automatic addr_t next_addr(input addr_t a);
	if (is_ptr(a))   // the last PTR unit continues into the window
		return (a == A_PTR + addr_t'(LANES - 1)) ? A_WIN : a + addr_t'(1);
	else if (is_win(a))   // the last window unit wraps to the first
		return (a == A_WIN + addr_t'(LANES - 1)) ? A_WIN : a + addr_t'(1);
	else
		return a;
endfunction

// bit position of lane k within the 32-bit word
function automatic logic [4:0] lane_lsb(input logic be, input logic [1:0] lane);
	if (!APB_BRIDGE)
		return 5'd0;
	return 5'((be ? (LANES - 1 - int'(lane)) : int'(lane)) * payload);
endfunction

// PSTRB bits covered by lane k
function automatic logic [3:0] lane_strb(input logic be, input logic [1:0] lane);
	return 4'(((1 << (payload / 8)) - 1) << (lane_lsb(be, lane) / 8));
endfunction

// ---------------------------------------------------------------------------
// synchronizers
// ---------------------------------------------------------------------------
logic [2:0] sync_sclk;
logic [2:0] sync_ss;
logic [1:0] sync_mosi;

always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n) begin
		sync_sclk <= 3'b000;
		sync_ss   <= 3'b111;
		sync_mosi <= 2'b00;
	end
	else begin
		sync_sclk <= {sync_sclk[1:0], SCLK};
		sync_ss   <= {sync_ss[1:0], SSB};
		sync_mosi <= {sync_mosi[0], MOSI};
	end
end

logic sclk_re, spi_start, spi_end, spi_active, d_i;

assign sclk_re    = (sync_sclk[2:1] == 2'b01);   // rising edge of SCLK
assign spi_start  = (sync_ss[2:1]   == 2'b10);   // SSB falling: frame starts
assign spi_end    = (sync_ss[2:1]   == 2'b01);   // SSB rising: frame ends
assign spi_active = ~sync_ss[1];
assign d_i        = sync_mosi[1];

// ---------------------------------------------------------------------------
// frame / unit tracking
// ---------------------------------------------------------------------------
localparam int SHW = ((header > payload) ? header : payload) - 1;   // shift register bits
localparam int CW  = $clog2(SHW + 1);                                // bit counter width
typedef logic [CW-1:0] cnt_t;
localparam cnt_t HDR_LAST  = cnt_t'(header - 1);
localparam cnt_t UNIT_LAST = cnt_t'(payload - 1);

logic [SHW-1:0] sh_in;     // MOSI bits received so far in this header/unit
cnt_t   bit_cnt;           // bit within current header/unit
logic   in_data;           // header received, now in data units
logic   rw;                // 1 = read frame
addr_t  cur_addr;          // SPI address of the current data unit
logic   single_done;       // single-unit register already got its unit
logic   ptr_wr_frame;      // this frame wrote PTR
logic   win_wr_frame;      // this frame wrote WINDOW
logic   load_pend;         // load next read unit into d_o on this clk

logic   unit_done, hdr_done, wr_unit;
logic [header-1:0] hdr_in;
unit_t  unit_in;

assign unit_done = spi_active && sclk_re && (bit_cnt == (in_data ? UNIT_LAST : HDR_LAST));
assign hdr_done  = unit_done && ~in_data;
assign hdr_in    = header'({sh_in, d_i});
assign unit_in   = payload'({sh_in, d_i});
// a data unit from the master that is written to cur_addr
assign wr_unit   = unit_done && in_data && ~rw && ~single_done;

always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n) begin
		bit_cnt      <= '0;
		sh_in        <= '0;
		in_data      <= 1'b0;
		rw           <= 1'b0;
		cur_addr     <= '0;
		single_done  <= 1'b0;
		ptr_wr_frame <= 1'b0;
		win_wr_frame <= 1'b0;
		load_pend    <= 1'b0;
	end
	else if (spi_start) begin
		bit_cnt      <= '0;
		in_data      <= 1'b0;
		rw           <= 1'b0;
		single_done  <= 1'b0;
		ptr_wr_frame <= 1'b0;
		win_wr_frame <= 1'b0;
		load_pend    <= 1'b0;
	end
	else begin
		load_pend <= 1'b0;
		if (spi_end)
			rw <= 1'b0;
		if (spi_active && sclk_re) begin
			sh_in   <= SHW'({sh_in, d_i});
			bit_cnt <= unit_done ? '0 : bit_cnt + cnt_t'(1);
		end
		if (hdr_done) begin
			in_data   <= 1'b1;
			rw        <= hdr_in[header-1];
			cur_addr  <= hdr_in[addrsz-1:0];
			load_pend <= hdr_in[header-1];
		end
		else if (unit_done && in_data) begin
			cur_addr  <= next_addr(cur_addr);
			load_pend <= rw;
			if (~is_ptr(cur_addr) && ~is_win(cur_addr))
				single_done <= 1'b1;
			if (wr_unit && is_ptr(cur_addr))
				ptr_wr_frame <= 1'b1;
			if (wr_unit && is_win(cur_addr))
				win_wr_frame <= 1'b1;
		end
	end
end

// ---------------------------------------------------------------------------
// direct register interface
// ---------------------------------------------------------------------------
always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n) begin
		reg_addr <= '0;
		addr_dv  <= 1'b0;
		rx_d     <= '0;
		rxdv     <= 1'b0;
	end
	else if (spi_start || spi_end) begin
		addr_dv <= 1'b0;
		rxdv    <= 1'b0;
	end
	else begin
		if (hdr_done && is_direct(hdr_in[addrsz-1:0]))
			reg_addr <= hdr_in[addrsz-1:0];
		// one clk after the header, the same edge that loads tx_d
		if (spi_active && in_data && is_direct(cur_addr))
			addr_dv <= 1'b1;
		if (wr_unit && is_direct(cur_addr)) begin
			rx_d <= unit_in;
			rxdv <= 1'b1;
		end
	end
end

assign rw_out = rw;

// ---------------------------------------------------------------------------
// bridge registers and request queues
// ---------------------------------------------------------------------------
logic [29:0] ptr_w;        // PTR[31:2]; PTR[1:0] are always 0
logic        big_endian;   // CTRL bit 0
logic        read_ahead;   // CTRL bit 1
logic        st_apb_err, st_underrun, st_overrun, st_partial, st_timeout;

logic [31:0] wbuf;         // window write word being assembled
logic [3:0]  wstrb;        // byte lanes of wbuf received
logic        wq_valid;     // queued APB write
logic [29:0] wq_addr;
logic [31:0] wq_data;
logic [3:0]  wq_strb;

logic        rq_valid;     // queued APB read (prefetch)
logic [29:0] rq_addr;
logic        rd_discard;   // in-flight read result is stale
logic [31:0] rbuf;         // prefetched word at PTR
logic        rbuf_valid;
logic [31:0] cur_word;     // word currently being read out on MISO
logic        cur_held;
logic        take_pend;    // a window unit was loaded from rbuf; claim the word
logic        take_valid;   //   on the unit's first SCLK edge (rbuf was valid at load)
logic        take_last;    //   ...and that unit was the last lane

// APB state machine (below)
typedef enum logic [1:0] {APB_IDLE, APB_SETUP, APB_ACCESS} apb_st_t;
apb_st_t apb_st;
logic    wq_take, rq_take, apb_done;

// PREADY timeout counter
localparam int TOW = (APB_TIMEOUT > 0) ? $clog2(APB_TIMEOUT + 1) : 1;
typedef logic [TOW-1:0] to_t;
localparam to_t TO_MAX = to_t'(APB_TIMEOUT);

to_t  apb_to_cnt;
logic apb_to_hit;
assign apb_to_hit = (apb_to_cnt == TO_MAX);

assign wq_take  = (apb_st == APB_IDLE) && wq_valid;
assign rq_take  = (apb_st == APB_IDLE) && ~wq_valid && rq_valid;
assign apb_done = (apb_st == APB_ACCESS) && PREADY;

logic busy;
assign busy = (apb_st != APB_IDLE) || wq_valid || rq_valid;

// lane of cur_addr within PTR or WINDOW (both start 4-aligned)
logic [1:0] lane;
logic       last_lane;
assign lane      = cur_addr[1:0];
assign last_lane = (int'(lane) == LANES - 1);

// --- window write: insert unit, commit a word on the last lane or at frame end ---
logic        win_wr;
logic [31:0] wbuf_nx;
logic [3:0]  wstrb_nx;
logic        commit_ev, commit_full, commit_do;
logic [31:0] commit_data;
logic [3:0]  commit_strb;

assign win_wr = wr_unit && is_win(cur_addr);

always_comb begin
	wbuf_nx = wbuf;
	wbuf_nx[lane_lsb(big_endian, lane) +: payload] = unit_in;
	wstrb_nx = wstrb | lane_strb(big_endian, lane);
end

assign commit_ev   = (win_wr && last_lane) || (spi_end && wstrb != 4'b0000);
assign commit_data = spi_end ? wbuf  : wbuf_nx;
assign commit_strb = spi_end ? wstrb : wstrb_nx;
assign commit_full = (commit_strb == 4'b1111);
assign commit_do   = commit_ev && (commit_full || PARTIAL_STROBE);

// --- PTR unit write ---
logic        ptr_wr;
/* verilator lint_off UNUSEDSIGNAL */
logic [31:0] ptr_wr_val;   // bits [1:0] are dropped: PTR is word-aligned
/* verilator lint_on UNUSEDSIGNAL */

assign ptr_wr = wr_unit && is_ptr(cur_addr);

always_comb begin
	ptr_wr_val = {ptr_w, 2'b00};
	ptr_wr_val[lane_lsb(big_endian, lane) +: payload] = unit_in;
end

// --- window read ---
// The first unit of a word is loaded onto MISO from rbuf ahead of time, but the
// word is only claimed (PTR advances, next prefetch starts) on that unit's first
// SCLK edge, once the host is really reading it. A frame that ends before then
// leaves PTR and rbuf untouched.
logic win_load, take;

assign win_load = load_pend && rw && is_win(cur_addr) && ~single_done;
assign take     = take_pend && spi_active && sclk_re;

// --- prefetch at frame end ---
//   pure PTR write frame           -> read the word at PTR
//   window write frame, READ_AHEAD -> read the word at the new PTR
logic fetch_end;
assign fetch_end = spi_end && ((ptr_wr_frame && ~win_wr_frame) || (read_ahead && win_wr_frame));

// any write to PTR or WINDOW makes prefetched data stale
logic invalidate;
assign invalidate = ptr_wr || win_wr;

always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n) begin
		ptr_w       <= '0;
		big_endian  <= BIG_ENDIAN;
		read_ahead  <= 1'b1;
		st_apb_err  <= 1'b0;
		st_underrun <= 1'b0;
		st_overrun  <= 1'b0;
		st_partial  <= 1'b0;
		st_timeout  <= 1'b0;
		wbuf        <= '0;
		wstrb       <= '0;
		wq_valid    <= 1'b0;
		wq_addr     <= '0;
		wq_data     <= '0;
		wq_strb     <= '0;
		rq_valid    <= 1'b0;
		rq_addr     <= '0;
		rd_discard  <= 1'b0;
		rbuf        <= '0;
		rbuf_valid  <= 1'b0;
		cur_word    <= '0;
		cur_held    <= 1'b0;
		take_pend   <= 1'b0;
		take_valid  <= 1'b0;
		take_last   <= 1'b0;
	end
	else if (APB_BRIDGE) begin
		// ---- CTRL / STATUS register writes (single-unit registers) ----
		if (wr_unit && cur_addr == A_CTRL) begin
			big_endian <= unit_in[0];
			read_ahead <= unit_in[1];
		end
		if (wr_unit && cur_addr == A_STATUS) begin   // write 1 to clear
			if (unit_in[1]) st_apb_err  <= 1'b0;
			if (unit_in[2]) st_underrun <= 1'b0;
			if (unit_in[3]) st_overrun  <= 1'b0;
			if (unit_in[4]) st_partial  <= 1'b0;
			if (unit_in[5]) st_timeout  <= 1'b0;
		end

		// ---- APB queue hand-off and completion ----
		if (wq_take)
			wq_valid <= 1'b0;
		if (rq_take) begin
			rq_valid   <= 1'b0;
			rd_discard <= 1'b0;
		end
		if (apb_done) begin
			if (PSLVERR)
				st_apb_err <= 1'b1;
			if (~PWRITE && ~rd_discard) begin
				rbuf       <= PRDATA;
				rbuf_valid <= 1'b1;
			end
		end
		if ((apb_st == APB_ACCESS) && ~PREADY && (APB_TIMEOUT != 0) && apb_to_hit)
			st_timeout <= 1'b1;

		// ---- PTR unit write ----
		if (ptr_wr)
			ptr_w <= ptr_wr_val[31:2];

		// ---- window write ----
		if (win_wr) begin
			wbuf  <= wbuf_nx;
			wstrb <= wstrb_nx;
		end
		if (commit_ev) begin
			wbuf  <= '0;
			wstrb <= '0;
			if (~commit_full)
				st_partial <= 1'b1;
			if (commit_do) begin
				if (wq_valid && ~wq_take)
					st_overrun <= 1'b1;            // write queue full: word dropped
				else begin
					wq_valid <= 1'b1;
					wq_addr  <= ptr_w;
					wq_data  <= commit_data;
					wq_strb  <= commit_strb;
				end
				ptr_w <= ptr_w + 30'd1;
			end
		end

		// ---- window read ----
		if (spi_start) begin
			cur_held  <= 1'b0;
			take_pend <= 1'b0;
		end
		if (win_load && ~cur_held) begin
			take_pend  <= 1'b1;
			take_valid <= rbuf_valid;
			take_last  <= last_lane;
		end
		if (win_load && last_lane)
			cur_held <= 1'b0;                      // word fully loaded into d_o
		if (take) begin
			take_pend <= 1'b0;
			cur_held  <= ~take_last;
			if (take_valid) begin
				cur_word   <= rbuf;
				rbuf_valid <= 1'b0;
				ptr_w      <= ptr_w + 30'd1;
				if (read_ahead) begin
					rq_valid <= 1'b1;
					rq_addr  <= ptr_w + 30'd1;
				end
			end
			else begin
				cur_word    <= '0;
				st_underrun <= 1'b1;
			end
		end

		// ---- prefetch at frame end ----
		if (fetch_end) begin
			rq_valid <= 1'b1;
			rq_addr  <= commit_do ? ptr_w + 30'd1 : ptr_w;
		end

		// ---- stale prefetch data ----
		if (invalidate) begin
			rbuf_valid <= 1'b0;
			rq_valid   <= 1'b0;
			rd_discard <= 1'b1;
		end
	end
end

// ---------------------------------------------------------------------------
// MISO: read unit mux and output shift register
// ---------------------------------------------------------------------------
logic [31:0] win_src;
unit_t       rd_unit;
unit_t       d_o;

assign win_src = cur_held ? cur_word : (rbuf_valid ? rbuf : 32'h0);

always_comb begin
	if (single_done)
		rd_unit = '0;                            // extra units in a single-unit frame
	else if (is_direct(cur_addr))
		rd_unit = tx_d;
	else if (is_ptr(cur_addr))
		rd_unit = payload'({ptr_w, 2'b00} >> lane_lsb(big_endian, lane));
	else if (is_win(cur_addr))
		rd_unit = payload'(win_src >> lane_lsb(big_endian, lane));
	else if (cur_addr == A_CTRL)
		rd_unit = payload'({read_ahead, big_endian});
	else if (cur_addr == A_STATUS)
		rd_unit = payload'({st_timeout, st_partial, st_overrun, st_underrun, st_apb_err, busy});
	else if (cur_addr == A_VERSION)
		rd_unit = payload'(VERSION);
	else
		rd_unit = '0;                            // reserved
end

always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n)
		d_o <= '0;
	else if (spi_start)
		d_o <= '0;
	else if (load_pend)
		d_o <= rd_unit;                          // next unit, one clk after its address is known
	else if (spi_active && sclk_re && in_data && rw)
		d_o <= payload'({d_o, 1'b0});
end

assign MISO = (in_data && rw) ? d_o[payload-1] : 1'b0;

// ---------------------------------------------------------------------------
// APB4 requester: one transfer at a time, writes before reads
// ---------------------------------------------------------------------------
assign PPROT = 3'b000;

always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n) begin
		apb_st     <= APB_IDLE;
		PADDR      <= '0;
		PSEL       <= 1'b0;
		PENABLE    <= 1'b0;
		PWRITE     <= 1'b0;
		PWDATA     <= '0;
		PSTRB      <= '0;
		apb_to_cnt <= '0;
	end
	else if (APB_BRIDGE) begin
		case (apb_st)
			APB_IDLE: begin
				if (wq_valid) begin
					PADDR  <= {wq_addr, 2'b00};
					PWRITE <= 1'b1;
					PWDATA <= wq_data;
					PSTRB  <= wq_strb;
					PSEL   <= 1'b1;
					apb_st <= APB_SETUP;
				end
				else if (rq_valid) begin
					PADDR  <= {rq_addr, 2'b00};
					PWRITE <= 1'b0;
					PSTRB  <= 4'b0000;
					PSEL   <= 1'b1;
					apb_st <= APB_SETUP;
				end
			end
			APB_SETUP: begin
				PENABLE    <= 1'b1;
				apb_to_cnt <= '0;
				apb_st     <= APB_ACCESS;
			end
			APB_ACCESS: begin
				if (PREADY) begin
					PSEL    <= 1'b0;
					PENABLE <= 1'b0;
					apb_st  <= APB_IDLE;
				end
				else if (~apb_to_hit)
					apb_to_cnt <= apb_to_cnt + to_t'(1);
			end
			default: apb_st <= APB_IDLE;
		endcase
	end
end

endmodule : spi_slave

`default_nettype wire
