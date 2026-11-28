/******************************************************************************
 *
 * Module      : dense_scheduler
 *
 * Description :
 *      Scheduler for dense GEMM descriptors.
 *
 * Responsibilities:
 *      - Compute tile traversal limits
 *      - Start and advance Tile Walker
 *      - Accept generated tile requests
 *      - Hold accepted tile request during transfer/compute
 *      - Handshake with Transfer Engine
 *      - Launch Compute Controller
 *      - Signal descriptor completion
 *
 ******************************************************************************/

`timescale 1ns/1ps

import descriptor_pkg::*;
import tile_pkg::*;

module dense_scheduler
(
    //--------------------------------------------------
    // Global
    //--------------------------------------------------

    input  logic clk,
    input  logic rst_n,

    //--------------------------------------------------
    // Descriptor Controller
    //--------------------------------------------------

    input  logic        start,
    input  logic        go,          // release the oldest loaded job to compute
    output logic        load_ready,  // loader idle and a buffer free
    output logic        loaded,      // pulse: a job's operands are in their buffer
    output logic        load_buf,    // scratchpad buffer the DMA writes
    output logic        comp_buf,    // scratchpad buffer the compute reads
    input  descriptor_t descriptor,

    output logic        dense_done,

    //--------------------------------------------------
    // Tile Walker Control
    //--------------------------------------------------

    output logic walker_start,
    output logic walker_next,

    //--------------------------------------------------
    // Tile Walker Limits
    //--------------------------------------------------

    output logic [15:0] max_tile_rows,
    output logic [15:0] max_tile_cols,
    output logic [15:0] max_tile_k,

    //--------------------------------------------------
    // Tile Walker Status
    //--------------------------------------------------

    input tile_context_t current_tile,

    input logic first_tile,
    input logic last_tile,
    input logic walker_done,

    //--------------------------------------------------
    // Tile Generator
    //--------------------------------------------------

    input tile_request_t generated_request,

    //--------------------------------------------------
    // Transfer Engine
    //--------------------------------------------------

    input  logic          transfer_ready,
    input  logic          transfer_done,

    output logic          transfer_valid,
    output tile_request_t transfer_request,

    //--------------------------------------------------
    // Compute Controller
    //--------------------------------------------------
    
    output logic          compute_start,
    input  logic          compute_done,

    output tile_request_t  compute_request

);


//==============================================================================
// Scheduler State Machine
//==============================================================================

typedef enum logic [3:0]
{
    IDLE,

    START_WALKER,

    ISSUE_TILE,

    WAIT_TRANSFER,

    WAIT_TRANSFER_DONE,

    START_COMPUTE,

    WAIT_COMPUTE_DONE,

    ADVANCE_TILE,

    COMPLETE

} dense_state_t;


dense_state_t state;
dense_state_t next_state;


//==============================================================================
// Latched Tile Request
//==============================================================================
//
// Once a transfer handshake occurs, the request is preserved here.
//
// This is important because the Tile Generator / Tile Walker may move
// to another tile while the current tile is still being transferred
// or computed.
//
//==============================================================================

tile_request_t current_request;


//==============================================================================
// Tile Count Calculation
//==============================================================================
//
// Number of tiles required in each dimension:
//
// ceil(rows / TILE_M)
// ceil(cols / TILE_N)
// ceil(k    / TILE_K)
//
//==============================================================================

always_comb
begin

    max_tile_rows =
        (descriptor.rows + TILE_M - 1) / TILE_M;

    max_tile_cols =
        (descriptor.cols + TILE_N - 1) / TILE_N;

    max_tile_k =
        (descriptor.k + TILE_K - 1) / TILE_K;

end


//==============================================================================
// Load / compute split (double buffering)
//
// The load side walks the job's tile, issues its transfer and, when the
// transfer is done, marks the scratchpad buffer it went into as full
// (`loaded` pulses). The compute side computes full buffers in load order,
// each job only after the scheduler releases it with `go`; `dense_done`
// pulses when that compute ends. With two buffers the next job's DMA runs
// while the current job computes. -DSINGLE_OPERAND_BUFFER: one buffer.
// Descriptors are one 8x8 tile each (checked below).
//==============================================================================
`ifdef SINGLE_OPERAND_BUFFER
localparam int NBUF = 1;
`else
localparam int NBUF = 2;
`endif

logic          lbuf, cbuf;               // buffer being loaded / next to compute
logic [1:0]    full;
logic [15:0]   slot_rows [0:1], slot_cols [0:1], slot_k [0:1];   // what the compute needs, per buffer
logic          go_pend;
logic          comp_busy_q;              // compute side: a compute is running

always_ff @(posedge clk or negedge rst_n)
begin
    if (!rst_n)
    begin
        state <= IDLE;
        current_request <= '0;
    end
    else
    begin
        state <= next_state;
        if (((state == ISSUE_TILE) || (state == WAIT_TRANSFER)) &&
            transfer_valid && transfer_ready)
            current_request <= generated_request;
    end
end

// load side
always_comb
begin
    next_state = state;
    case (state)
        IDLE:               if (start) next_state = START_WALKER;
        START_WALKER:       next_state = ISSUE_TILE;
        ISSUE_TILE:         if (generated_request.valid && transfer_ready) next_state = WAIT_TRANSFER_DONE;
                            else next_state = WAIT_TRANSFER;
        WAIT_TRANSFER:      if (generated_request.valid && transfer_ready) next_state = WAIT_TRANSFER_DONE;
        WAIT_TRANSFER_DONE: if (transfer_done) next_state = IDLE;
        default:            next_state = IDLE;
    endcase
end

assign loaded     = (state == WAIT_TRANSFER_DONE) && transfer_done;
assign load_ready = (state == IDLE) && !full[lbuf];
assign load_buf   = lbuf;
assign comp_buf   = cbuf;

// compute side
wire comp_fire = !comp_busy_q && full[cbuf] && (go_pend || go);

always_ff @(posedge clk or negedge rst_n)
begin
    if (!rst_n)
    begin
        lbuf <= 1'b0; cbuf <= 1'b0; full <= 2'b00; go_pend <= 1'b0; comp_busy_q <= 1'b0;
                for (int i = 0; i < 2; i++) begin slot_rows[i] <= '0; slot_cols[i] <= '0; slot_k[i] <= '0; end
    end
    else
    begin
        if (go) go_pend <= 1'b1;
        if (loaded)
        begin
            full[lbuf]     <= 1'b1;
                        slot_rows[lbuf] <= current_request.rows;
            slot_cols[lbuf] <= current_request.cols;
            slot_k[lbuf]    <= current_request.k_size;
            if (NBUF == 2) lbuf <= ~lbuf;
        end
        if (comp_fire)
        begin
            comp_busy_q <= 1'b1;
            go_pend     <= 1'b0;
        end
        else if (comp_busy_q && compute_done)
        begin
            comp_busy_q <= 1'b0;
            full[cbuf]  <= 1'b0;
            if (NBUF == 2) cbuf <= ~cbuf;
        end
    end
end

// synthesis translate_off
always_ff @(posedge clk)
    if (rst_n && loaded && !current_request.last_tile)
        $error("dense_scheduler: multi-tile descriptors are not supported");
// synthesis translate_on

always_comb
begin
    walker_start     = (state == START_WALKER);
    walker_next      = 1'b0;
    transfer_valid   = 1'b0;
    transfer_request = current_request;
    if ((state == ISSUE_TILE) || (state == WAIT_TRANSFER))
    begin
        transfer_request = generated_request;
        transfer_valid   = generated_request.valid;
    end
    compute_start   = comp_fire;
        compute_request        = '0;
    compute_request.rows   = slot_rows[cbuf];
    compute_request.cols   = slot_cols[cbuf];
    compute_request.k_size = slot_k[cbuf];
    dense_done      = comp_busy_q && compute_done;
end

endmodule
