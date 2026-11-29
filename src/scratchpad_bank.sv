//==============================================================================
// Module      : scratchpad_bank
// Project     : Descriptor-Driven RISC-V AI Accelerator
// Description :
//   Parameterizable true dual-port synchronous scratchpad memory bank.
//==============================================================================

`timescale 1ns/1ps
`default_nettype none

module scratchpad_bank #(

    parameter int DATA_WIDTH = 32,
    parameter int MATRIX_DIM = 8,
    parameter int DEPTH      = MATRIX_DIM * MATRIX_DIM,
    parameter int ADDR_WIDTH = $clog2(DEPTH)

)(
    input  logic clk,
    input  logic rst,

    //==========================
    // DMA Port
    //==========================
    input  logic                    dma_en,
    input  logic                    dma_we,
    input  logic [ADDR_WIDTH-1:0]   dma_addr,
    input  logic [DATA_WIDTH-1:0]   dma_wdata,
    // Optional: write a 64-bit DMA beat in one cycle (dma_wdata -> even word
    // dma_addr, dma_wdata_hi -> odd word dma_addr+1). Unconnected = old behaviour.
    input  logic                    dma_pair,
    input  logic [DATA_WIDTH-1:0]   dma_wdata_hi,
    output logic [DATA_WIDTH-1:0]   dma_rdata,

    //==========================
    // Compute Port
    //==========================
    input  logic                    compute_en,
    input  logic                    compute_we,
    input  logic [ADDR_WIDTH-1:0]   compute_addr,
        input  logic [DATA_WIDTH-1:0]   compute_wdata,
    output logic [DATA_WIDTH-1:0]   compute_rdata,
    // -DWIDE_MAC: the 8 words of the aligned row holding compute_addr, same
    // latency as compute_rdata (word j at [DATA_WIDTH*j +: DATA_WIDTH]); else 0
    output logic [8*DATA_WIDTH-1:0] compute_rdata_wide

);

    //==========================================================================
    // Parameter Checking
    //==========================================================================

    initial begin
        if (DATA_WIDTH <= 0)
            $fatal("scratchpad_bank: DATA_WIDTH must be > 0");

        if (MATRIX_DIM <= 0)
            $fatal("scratchpad_bank: MATRIX_DIM must be > 0");

        if (DEPTH <= 0)
            $fatal("scratchpad_bank: DEPTH must be > 0");
    end

    //==========================================================================
    // Memory Array
    //==========================================================================

    // Storage is split into an even-word and an odd-word half, each with the
    // usual two ports (DMA, compute). A 64-bit DMA beat always covers one even
    // and the following odd word, so both halves are written in the same cycle
    // without a third write port.
    localparam int HDEPTH = (DEPTH + 1) / 2;
    (* ram_style = "block" *)
    logic [DATA_WIDTH-1:0] mem_e [0:HDEPTH-1];
    (* ram_style = "block" *)
    logic [DATA_WIDTH-1:0] mem_o [0:HDEPTH-1];

    logic [DATA_WIDTH-1:0] dma_rdata_stage1;
    logic [DATA_WIDTH-1:0] dma_rdata_stage2;
    logic [DATA_WIDTH-1:0] compute_rdata_stage1;
    logic [DATA_WIDTH-1:0] compute_rdata_stage2;

    wire                  dma_odd = dma_addr[0];
    wire [ADDR_WIDTH-1:0] dma_idx = dma_addr >> 1;
    wire                  dma_is_pair = (dma_pair === 1'b1);
    wire                  cmp_odd = compute_addr[0];
    wire [ADDR_WIDTH-1:0] cmp_idx = compute_addr >> 1;

    // Testbenches preload / inspect the halves directly: word a lives in
    // mem_o[a/2] if a is odd, else mem_e[a/2] (see compute_controller_tb).

always_ff @(posedge clk) begin
    if (rst) begin
        dma_rdata_stage1 <= '0;
        dma_rdata_stage2 <= '0;
    end
    else begin
        dma_rdata_stage2 <= dma_rdata_stage1;
        if (dma_en) begin
            dma_rdata_stage1 <= dma_odd ? mem_o[dma_idx] : mem_e[dma_idx];
            if (dma_we) begin
                if (dma_is_pair) begin
                    mem_e[dma_idx] <= dma_wdata;
                    mem_o[dma_idx] <= dma_wdata_hi;
                end
                else if (dma_odd)
                    mem_o[dma_idx] <= dma_wdata;
                else
                    mem_e[dma_idx] <= dma_wdata;
            end
        end
    end
end

always_ff @(posedge clk) begin
    if (rst) begin
        compute_rdata_stage1 <= '0;
        compute_rdata_stage2 <= '0;
    end
    else begin
        compute_rdata_stage2 <= compute_rdata_stage1;
        if (compute_en) begin
            compute_rdata_stage1 <= cmp_odd ? mem_o[cmp_idx] : mem_e[cmp_idx];
            if (compute_we) begin
                if (cmp_odd) mem_o[cmp_idx] <= compute_wdata;
                else         mem_e[cmp_idx] <= compute_wdata;
            end
        end
    end
end

`ifndef SYNTHESIS
    always @(posedge clk)
        if (!rst && dma_en && dma_we && dma_is_pair && dma_odd)
            $display("[%0t] scratchpad_bank: pair write to odd address %0d (must be even)", $time, dma_addr);
`endif

`ifdef WIDE_MAC
    logic [8*DATA_WIDTH-1:0] wide_stage1, wide_stage2;
    wire  [ADDR_WIDTH-1:0]   row_idx = cmp_idx & ~ADDR_WIDTH'(3);      // 4 even + 4 odd words
    always_ff @(posedge clk) begin
        if (rst) begin
            wide_stage1 <= '0; wide_stage2 <= '0;
        end else begin
            wide_stage2 <= wide_stage1;
            if (compute_en)
                for (int t = 0; t < 4; t++) begin
                    wide_stage1[DATA_WIDTH*(2*t)   +: DATA_WIDTH] <= mem_e[row_idx + t];
                    wide_stage1[DATA_WIDTH*(2*t+1) +: DATA_WIDTH] <= mem_o[row_idx + t];
                end
        end
    end
    assign compute_rdata_wide = wide_stage2;
`else
    assign compute_rdata_wide = '0;
`endif

assign dma_rdata     = dma_rdata_stage2;
assign compute_rdata = compute_rdata_stage2;

endmodule

`default_nettype wire
