// apb_slave_model
//
// Simulation-only APB4 completer for spi_tb: 1024 x 32-bit words indexed by
// PADDR[11:2], honors PSTRB, and counts reads and writes per word so tests can
// check which addresses the bridge touched. Wait states, PSLVERR and a hang
// (PREADY never returned) are controlled by the testbench.

`timescale 1ns / 100ps
`default_nettype none

module apb_slave_model (
	input  wire         clk,
	input  wire         reset_n,
	input  wire  [31:0] PADDR,
	input  wire         PSEL,
	input  wire         PENABLE,
	input  wire         PWRITE,
	input  wire  [31:0] PWDATA,
	input  wire  [3:0]  PSTRB,
	output logic [31:0] PRDATA,
	output logic        PREADY,
	output logic        PSLVERR,
	// test controls
	input  wire  [15:0] wait_cycles,  // clk cycles of PREADY low in the access phase
	input  wire         hang,         // hold PREADY low while set
	input  wire  [31:0] err_addr,     // return PSLVERR for this address
	input  wire         clr_cnt       // clear the access counters
);

logic [31:0] mem    [0:1023];
int          rd_cnt [0:1023];
int          wr_cnt [0:1023];
logic [15:0] cnt;

wire  [9:0]  idx = PADDR[11:2];
wire  [31:0] merged = { PSTRB[3] ? PWDATA[31:24] : mem[idx][31:24],
                        PSTRB[2] ? PWDATA[23:16] : mem[idx][23:16],
                        PSTRB[1] ? PWDATA[15:8]  : mem[idx][15:8],
                        PSTRB[0] ? PWDATA[7:0]   : mem[idx][7:0] };

initial begin
	for (int i = 0; i < 1024; i++)
		mem[i] = '0;
end

always_ff @(posedge clk or negedge reset_n)
begin
	if (~reset_n) begin
		PREADY  <= 1'b0;
		PSLVERR <= 1'b0;
		PRDATA  <= '0;
		cnt     <= '0;
		for (int i = 0; i < 1024; i++) begin
			rd_cnt[i] <= 0;
			wr_cnt[i] <= 0;
		end
	end
	else begin
		PREADY  <= 1'b0;
		PSLVERR <= 1'b0;
		if (clr_cnt) begin
			for (int i = 0; i < 1024; i++) begin
				rd_cnt[i] <= 0;
				wr_cnt[i] <= 0;
			end
		end
		else if (PSEL && PENABLE && ~PREADY && ~hang) begin
			if (cnt < wait_cycles)
				cnt <= cnt + 16'd1;
			else begin
				cnt     <= '0;
				PREADY  <= 1'b1;
				PSLVERR <= (PADDR == err_addr);
				if (PWRITE) begin
					mem[idx]    <= merged;
					wr_cnt[idx] <= wr_cnt[idx] + 1;
				end
				else begin
					PRDATA      <= mem[idx];
					rd_cnt[idx] <= rd_cnt[idx] + 1;
				end
			end
		end
	end
end

endmodule : apb_slave_model

`default_nettype wire
