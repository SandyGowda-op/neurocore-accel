/******************************************************************************
 *
 * Module      : scheduler_engine
 *
 * Description :
 *      Central execution controller for the Intelligent DMA.
 *
 *      Responsibilities:
 *   - Receive execution request from Descriptor Controller
 *   - Select Dense or Sparse Scheduler
 *   - Start selected Scheduler
 *   - Monitor scheduler execution
 *   - Report completion/error back to Descriptor Controller
 ******************************************************************************/

`timescale 1ns/1ps

import descriptor_pkg::*;
import dma_pkg::*;

module scheduler_engine
#(
    parameter bit VERBOSE = 1'b0
)
(
    //----------------------------------------------------------
    // Global Signals
    //----------------------------------------------------------

    input logic clk,
    input logic rst,

    //----------------------------------------------------------
    // Descriptor Controller Interface
    //----------------------------------------------------------

    input logic scheduler_start,

    input scheduler_mode_t scheduler_mode,

    input descriptor_t descriptor_in,

    //----------------------------------------------------------
    // Status Outputs
    //----------------------------------------------------------

    output logic scheduler_busy,

    output logic scheduler_done,

        output logic scheduler_error,
        output logic wb_busy_o,         // background write-back of the previous job still running
    output logic job_retired,       // one pulse per job once its results are in memory

    //----------------------------------------------------------
    // Dense Result Observation (pass-through)
    //----------------------------------------------------------

    output logic              debug_dense_result_valid,
    output logic [15:0]       debug_dense_result_row,
    output logic [15:0]       debug_dense_result_col,
    output logic signed [63:0] debug_dense_result_data,
    output logic [31:0]       debug_dense_mac_count,

    //----------------------------------------------------------
    // Sparse Result Observation (pass-through)
    //----------------------------------------------------------

    output logic signed [63:0] debug_sparse_result [0:7][0:7],
    output logic [31:0]        debug_sparse_mac_count,

    //----------------------------------------------------------
    // Indexed Single-Element Read (for FMAC_READ)
    //
    // debug_sparse_result above is a live 8x8 array output -- crossing it
    // through another port boundary (accelerator_top, then riscv_pipeline)
    // hits the same Icarus 2D-unpacked-array-port propagation bug the
    // testbench already worked around with a hierarchical ref (see
    // accelerator_top_tb.sv). Dense has the opposite problem: it's a
    // one-shot valid/row/col/data STREAM with nothing to index after the
    // fact. This port solves both: read_index selects one flat element
    // (row=index[5:3], col=index[2:0]) from whichever mode this job
    // actually ran -- sparse read straight off the live array, dense read
    // off a small buffer captured here as debug_dense_result_valid pulses
    // by during the job. Only a single 64-bit scalar ever crosses a port
    // boundary -- never the array itself.
    //----------------------------------------------------------

    input  logic [5:0]         result_read_index,
    output logic signed [63:0] result_read_data,

    //----------------------------------------------------------
    // CPU access to the shared accelerator memory (LW / SW window)
    //----------------------------------------------------------

    input  logic [31:0]        shm_cpu_rd_addr,
    output logic [31:0]        shm_cpu_rd_data,
    input  logic               shm_cpu_wr_en,
    input  logic [31:0]        shm_cpu_wr_addr,
    input  logic [31:0]        shm_cpu_wr_data

);

//----------------------------------------------------------
// Scheduler Engine FSM States
//----------------------------------------------------------

typedef enum logic [2:0]
{
    SCHED_IDLE,

    SCHED_SELECT,

    SCHED_START,

    SCHED_WAIT,

    SCHED_COMPLETE,

    SCHED_ERROR,

        // operands loaded: wait for the compute stage, then release the job to it
    SCHED_HANDOFF

} scheduler_state_t;

//----------------------------------------------------------
// Internal Registers
//----------------------------------------------------------

scheduler_state_t current_state;
scheduler_state_t next_state;

descriptor_t descriptor_reg;

scheduler_mode_t active_scheduler;

//----------------------------------------------------------
// Dense Scheduler Interface
//----------------------------------------------------------

logic dense_start;
logic dense_go, dense_load_ready, dense_loaded;

logic dense_busy;

logic dense_done;

logic dense_error;

//----------------------------------------------------------
// Sparse Scheduler Interface
//----------------------------------------------------------

logic sparse_start;
logic sparse_go, sparse_load_ready, sparse_loaded;

logic sparse_busy;

logic sparse_done;

logic sparse_error;

//----------------------------------------------------------
// Dense / Sparse Subsystem Instances
//
// dense_subsystem_wrapper and sparse_subsystem_wrapper are each
// self-contained (own transfer engine + own private memory model),
// so dispatch here is just: latch the descriptor, pulse the selected
// subsystem's start, wait for its done pulse. Neither subsystem
// exposes an error output today, so *_error stays tied low -- there
// is no timeout/error detection at this level yet. That is a gap
// worth closing before this runs unattended.
//----------------------------------------------------------

assign dense_error  = 1'b0;
assign sparse_error = 1'b0;

//----------------------------------------------------------
// Result write-back (FLAG_WRITEBACK)
//----------------------------------------------------------

logic        job_is_sparse;     // set once per job at SCHED_SELECT (see below)
// Background write-back: a job launches its write-back and completes; the
// write-back then runs while the next job fetches its descriptor and loads its
// operands. Its parameters are latched at launch, so the next job's
// descriptor can replace descriptor_reg meanwhile.
logic        wb_busy;           // write-back engine running
logic        wb_launch;         // this cycle: start the current job's write-back
logic [31:0] wb_dst;
logic [31:0] wb_strideC;
logic [7:0]  wb_bpe;
logic        wb_acc, wb_relu, wb_sparse;
logic        wb_raw_hazard;     // next job would read what the write-back is still writing
// Compute stage (double buffering): the job whose operands are loaded and that
// is computing. The scheduler's own state machine handles the next job's
// load meanwhile; at most one job is in each stage.
logic        c_valid;           // a job is in the compute stage
logic        c_finished;        // its compute has ended (waiting for the write-back engine)
logic        c_sparse, c_wb, c_acc, c_relu;
logic [31:0] c_dst, c_strideC;
logic [7:0]  c_bpe;
logic        handoff;           // this cycle: the loaded job enters the compute stage
logic        c_done_now;        // the compute-stage job's subsystem reports done
logic [5:0]  wb_idx;
logic        wb_active;
logic [31:0] wb_addr;
logic [31:0] wb_data;
logic        dense_wb_en;
logic        sparse_wb_en;
logic        wb_needed;         // FLAG_WRITEBACK or FLAG_ACCUMULATE
logic [31:0] shm_rd_addr_int;   // shared-memory word read port: CPU, or write-back during RMW
logic [31:0] shm_rd_data_int;

//----------------------------------------------------------
// Shared accelerator memory: ONE memory for both subsystems (they never run
// at the same time) and the CPU window. Sparse image at offset 0, dense image
// at offset 0x1_0000 (so dense data lives at 0x1001_0000 and up).
//----------------------------------------------------------

logic        de_req_valid, de_req_ready, sp_req_valid, sp_req_ready;
logic [31:0] de_req_addr, de_req_bytes, sp_req_addr, sp_req_bytes;
logic        shm_req_valid, shm_req_ready, shm_rvalid, shm_rlast;
logic [31:0] shm_req_addr, shm_req_bytes;
logic [63:0] shm_rdata;
logic        shm_wr_en;
logic [31:0] shm_wr_addr, shm_wr_data;

dense_subsystem_wrapper #(
    .VERBOSE (VERBOSE),
    .EXT_MEM (1'b1)
) u_dense_subsystem (

    .clk (clk),
    .rst (rst),

        .start      (dense_start),
    .go         (dense_go),
    .load_ready (dense_load_ready),
    .loaded     (dense_loaded),
    .descriptor (descriptor_reg),

    .dense_done (dense_done),

    .transfer_busy (),
    .transfer_done (),

    .debug_spad_bank         (),
    .debug_spad_address      (),
    .debug_spad_write_data   (),
    .debug_spad_write_enable (),

    .debug_compute_result_valid (debug_dense_result_valid),
    .debug_compute_result_row   (debug_dense_result_row),
    .debug_compute_result_col   (debug_dense_result_col),
    .debug_compute_result_data  (debug_dense_result_data),

    .debug_compute_cycle_count  (),
    .debug_compute_a_read_count (),
    .debug_compute_b_read_count (),
    .debug_compute_mac_count    (debug_dense_mac_count),
    .debug_compute_output_count (),

    .wb_en   (1'b0),            // write-back goes to the shared memory below
    .wb_addr ('0),
    .wb_data ('0),

    .ext_mem_req_valid (de_req_valid),
    .ext_mem_req_ready (de_req_ready),
    .ext_mem_req_addr  (de_req_addr),
    .ext_mem_req_bytes (de_req_bytes),
    .ext_mem_rvalid    (shm_rvalid && !job_is_sparse),
    .ext_mem_rdata     (shm_rdata),
    .ext_mem_rlast     (shm_rlast)
);

assign dense_busy = ~dense_done;

sparse_subsystem_wrapper #(
    .VERBOSE (VERBOSE),
    .EXT_MEM (1'b1)
) u_sparse_subsystem (

    .clk (clk),
    .rst (rst),

        .start      (sparse_start),
    .go         (sparse_go),
    .load_ready (sparse_load_ready),
    .loaded     (sparse_loaded),
    .descriptor (descriptor_reg),

    .sparse_done (sparse_done),

    .transfer_busy (),
    .transfer_done (),

    .debug_compute_result     (debug_sparse_result),
    .debug_compute_mac_count  (debug_sparse_mac_count),

    .wb_en   (1'b0),
    .wb_addr ('0),
    .wb_data ('0),

    .ext_mem_req_valid (sp_req_valid),
    .ext_mem_req_ready (sp_req_ready),
    .ext_mem_req_addr  (sp_req_addr),
    .ext_mem_req_bytes (sp_req_bytes),
    .ext_mem_rvalid    (shm_rvalid && job_is_sparse),
    .ext_mem_rdata     (shm_rdata),
    .ext_mem_rlast     (shm_rlast)
);

// the subsystem of the current job owns the memory's DMA channel
assign shm_req_valid = job_is_sparse ? sp_req_valid : de_req_valid;
assign shm_req_addr  = job_is_sparse ? sp_req_addr  : de_req_addr;
assign shm_req_bytes = job_is_sparse ? sp_req_bytes : de_req_bytes;
assign sp_req_ready  =  job_is_sparse && shm_req_ready;
assign de_req_ready  = !job_is_sparse && shm_req_ready;

// one write port: result write-back, or a CPU store through the window
// (never both: the CPU's window guard stalls stores while a job runs)
assign shm_wr_en   = dense_wb_en || sparse_wb_en || (shm_cpu_wr_en === 1'b1);
assign shm_wr_addr = wb_active ? wb_addr : shm_cpu_wr_addr;
assign shm_wr_data = wb_active ? wb_data : shm_cpu_wr_data;

main_memory_model #(
    .DATA_WIDTH        (64),
    .MEMORY_SIZE       (131072),
    .MEMORY_LATENCY    (3),
    .MEMORY_INIT_FILE  ("mem files/sparse_data_memory.mem"),
    .MEMORY_INIT_FILE2 ("mem files/dense_data_memory.mem"),
    .INIT2_OFFSET      (32'h0001_0000),
    .VERBOSE           (VERBOSE)
) u_shared_memory (
    .clk           (clk),
    .rst           (rst),
    .mem_req_valid (shm_req_valid),
    .mem_req_ready (shm_req_ready),
    .mem_req_addr  (shm_req_addr),
    .mem_req_bytes (shm_req_bytes),
    .mem_req_write (1'b0),
    .mem_rvalid    (shm_rvalid),
    .mem_rdata     (shm_rdata),
    .mem_rlast     (shm_rlast),
    .mem_wr_en     (shm_wr_en),
    .mem_wr_addr   (shm_wr_addr),
    .mem_wr_data   (shm_wr_data),
    .cpu_rd_addr   (shm_rd_addr_int),
    .cpu_rd_data   (shm_rd_data_int)
);

assign sparse_busy = ~sparse_done;

//----------------------------------------------------------
// Indexed Single-Element Read (for FMAC_READ) -- see port comment above
//----------------------------------------------------------

// active_scheduler is latched at SCHED_SELECT and only changes at the next
// job's SCHED_SELECT, so this stays valid for the whole job, exactly the
// window a CPU-side accel_done_reg would gate a read to.
assign job_is_sparse = (active_scheduler != SCHEDULER_DENSE);

// Dense has no storage of its own -- debug_dense_result_valid/row/col/data
// is a one-shot stream, gone the cycle after it pulses. Capture it here so
// there's something to index into after the job finishes. Sized for the
// current fixed 8x8 tile; row/col truncated to [2:0] on that assumption.
logic signed [63:0] dense_result_buf [0:7][0:7];

always_ff @(posedge clk) begin
    if (debug_dense_result_valid)
        dense_result_buf[debug_dense_result_row[2:0]][debug_dense_result_col[2:0]]
            <= debug_dense_result_data;
end

// While writing results back, the internal write-back counter selects the
// element; otherwise the CPU's FMAC_READ index does. The CPU cannot be reading
// then: all_done (and so accel_done_reg) only rises after write-back ends.
wire [5:0] rd_index        = wb_busy ? wb_idx : result_read_index;
wire [2:0] result_read_row = rd_index[5:3];
wire [2:0] result_read_col = rd_index[2:0];

// Sparse source array. debug_sparse_result is a port arriving from
// sparse_subsystem_wrapper -- exactly the one-boundary 2D-unpacked-array
// hop Icarus fails to propagate. Under Icarus only, read the leaf array
// by hierarchical path instead (same path accelerator_top_tb.sv uses);
// every other tool takes the clean port path. Proper fix is to push this
// index mux down into sparse_subsystem_wrapper/sparse_datapath so no
// array ever crosses a port -- needs those files.
`ifdef __ICARUS__
wire signed [63:0] sparse_elem =
    u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.result[result_read_row][result_read_col];
`else
wire signed [63:0] sparse_elem = debug_sparse_result[result_read_row][result_read_col];
`endif

assign result_read_data = (wb_busy ? wb_sparse : job_is_sparse)
    ? sparse_elem
    : dense_result_buf[result_read_row][result_read_col];

// element (row, col) goes to dst_addr + row*strideC + col*bytes_per_element
assign wb_active = wb_busy;
assign wb_busy_o = wb_busy || c_valid;   // background work: a compute or a write-back
assign wb_addr   = wb_dst
                 + ({29'd0, result_read_row} * wb_strideC)
                 + ({29'd0, result_read_col} * {24'd0, wb_bpe});
// FLAG_ACCUMULATE: dst += C (read old dst word, add, write back in the same
// cycle). The read port is the CPU's; the CPU is stalled while a job runs, so
// the write-back can borrow it. Sums wrap at 32 bits.
assign wb_needed       = descriptor_reg.flags[FLAG_WRITEBACK] || descriptor_reg.flags[FLAG_ACCUMULATE]
                       || descriptor_reg.flags[FLAG_RELU_ENABLE];      // of the job being loaded
assign shm_rd_addr_int = wb_active ? wb_addr : shm_cpu_rd_addr;
assign shm_cpu_rd_data = shm_rd_data_int;
logic [31:0] wb_sum;
`ifdef NO_ACCUMULATE
// negative control: accumulate behaves like plain write-back
assign wb_sum    = result_read_data[31:0];
`else
assign wb_sum    = wb_acc ? (shm_rd_data_int + result_read_data[31:0])
                          : result_read_data[31:0];
`endif
// FLAG_RELU_ENABLE: clamp the stored value (after accumulation) at 0.
// For a K-split layer, set it on the last tile only.
`ifdef NO_RELU
assign wb_data   = wb_sum;
`else
assign wb_data   = (wb_relu && wb_sum[31]) ? 32'd0 : wb_sum;
`endif

`ifdef NO_WRITEBACK
// negative control: the state machine still spends the cycles, nothing is written
assign dense_wb_en  = 1'b0;
assign sparse_wb_en = 1'b0;
`else
assign dense_wb_en  = wb_active && !wb_sparse;
assign sparse_wb_en = wb_active &&  wb_sparse;
`endif

// ---- compute stage ----------------------------------------------------
`ifdef WIDE_MAC
// The 8-lane 2:4 engine stores a row of 8 results every 5 cycles, faster than
// the write-back reads them (1 per cycle), so a 2:4 compute must not start
// while a 2:4 write-back is still reading. (The dense engine sends 8 results
// per 9+ cycles, slower than the write-back, which starts first.)
wire wide_wb_block = job_is_sparse && wb_busy && wb_sparse;
`else
wire wide_wb_block = 1'b0;
`endif
assign handoff    = (current_state == SCHED_HANDOFF) && !c_valid && !wide_wb_block;
assign dense_go   = handoff && !job_is_sparse;
assign sparse_go  = handoff &&  job_is_sparse;
assign c_done_now = c_valid && !c_finished && (c_sparse ? sparse_done : dense_done);
wire   c_end      = c_finished || c_done_now;           // compute over
// A finished job launches its write-back as soon as the engine is free (it
// is almost always free: a compute lasts far longer than 64 cycles).
assign wb_launch  = c_valid && c_end && c_wb && !wb_busy;
wire   c_leave    = c_valid && c_end && (!c_wb || !wb_busy);

always_ff @(posedge clk) begin
    if (rst) begin
        c_valid <= 1'b0; c_finished <= 1'b0; c_sparse <= 1'b0; c_wb <= 1'b0; c_acc <= 1'b0; c_relu <= 1'b0;
        c_dst <= '0; c_strideC <= '0; c_bpe <= '0;
    end else begin
        if (c_done_now) c_finished <= 1'b1;
        if (c_leave) begin c_valid <= 1'b0; c_finished <= 1'b0; end
        if (handoff) begin
            c_valid    <= 1'b1;
            c_finished <= 1'b0;
            c_sparse   <= job_is_sparse;
            c_wb       <= wb_needed;
            c_acc      <= descriptor_reg.flags[FLAG_ACCUMULATE];
            c_relu     <= descriptor_reg.flags[FLAG_RELU_ENABLE];
            c_dst      <= descriptor_reg.dst_addr;
            c_strideC  <= 32'(descriptor_reg.strideC);
            c_bpe      <= 8'(descriptor_reg.bytes_per_element);
        end
    end
end

always_ff @(posedge clk) begin
    if (rst) begin
        wb_busy <= 1'b0; wb_idx <= 6'd0;
        wb_dst <= '0; wb_strideC <= '0; wb_bpe <= '0; wb_acc <= 1'b0; wb_relu <= 1'b0; wb_sparse <= 1'b0;
    end else if (wb_launch) begin
        wb_busy    <= 1'b1;
        wb_idx     <= 6'd0;
                wb_dst     <= c_dst;
        wb_strideC <= c_strideC;
        wb_bpe     <= c_bpe;
        wb_acc     <= c_acc;
        wb_relu    <= c_relu;
        wb_sparse  <= c_sparse;
    end else if (wb_busy) begin
        wb_idx <= wb_idx + 6'd1;
        if (wb_idx == 6'd63) wb_busy <= 1'b0;
    end
end

// Read-after-write guard: the next job must not start loading operands from
// memory that the previous job's write-back is still writing (e.g. layer 2
// reading layer 1's output). Conservative byte ranges: each 8-row operand spans
// [base, base + 8*stride); metadata 64 B; the write-back target [dst, dst + 8*strideC).
function automatic logic ranges_overlap(input logic [31:0] a_lo, input logic [31:0] a_len,
                                        input logic [31:0] b_lo, input logic [31:0] b_len);
    ranges_overlap = (a_lo < b_lo + b_len) && (b_lo < a_lo + a_len);
endfunction
wire [31:0] wb_len = 32'd8 * wb_strideC;
wire [31:0] c_len  = 32'd8 * c_strideC;

// A job retires when its results are visible: at the end of its write-back,
// or at completion if it writes nothing back. The two cannot coincide: a
// write-back lasts 64 cycles and the shortest job well over 300.
assign job_retired = (wb_busy && wb_idx == 6'd63)
                  || (c_valid && c_end && !c_wb && c_leave);

// 2:4 result writes, seen from here for the check above
// synthesis translate_off
wire       sparse_res_we  = (u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.state
                             == u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.FINAL)
                         || ((u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.state
                             == u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.CLR)
                             && u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.have_prev);
wire [5:0] sparse_res_idx = {u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.prev_row,
                             u_sparse_subsystem.u_sparse_datapath.u_sparse_compute_8x8.prev_col};
// synthesis translate_on
// The write-back reads the live result arrays while the next job of the same
// kind may already be computing into them. Both go in row-major order; the
// write-back reads one element per cycle from the cycle after launch, and the
// compute writes element i no earlier than about 5*i cycles after it starts
// (which is after the launch), so the write-back is always ahead. Checked
// here in simulation: a result written to an index the write-back has not
// read yet is an error.
// synthesis translate_off
always_ff @(posedge clk) if (!rst) begin
    if (wb_busy && !wb_sparse && debug_dense_result_valid
        && {debug_dense_result_row[2:0], debug_dense_result_col[2:0]} > wb_idx)
        $error("scheduler_engine: dense result %0d overwritten before write-back read it", 
               {debug_dense_result_row[2:0], debug_dense_result_col[2:0]});
    if (wb_busy && wb_sparse && sparse_res_we && sparse_res_idx > wb_idx)
        $error("scheduler_engine: 2:4 result %0d overwritten before write-back read it", sparse_res_idx);
    if ((wb_busy && wb_idx == 6'd63) && (c_valid && c_end && !c_wb && c_leave))
        $error("scheduler_engine: two jobs retired in one cycle");
end
// synthesis translate_on
`ifdef NO_WB_RAW_GUARD
assign wb_raw_hazard = 1'b0;     // negative control: next job may read stale data
`else
// A pending result is one the compute-stage job will write back, or one the
// write-back engine is still writing.
wire src_hits_wb = wb_busy && (
       ranges_overlap(descriptor_in.srcA_addr, 32'd8 * 32'(descriptor_in.strideA), wb_dst, wb_len)
    || ranges_overlap(descriptor_in.srcB_addr, 32'd8 * 32'(descriptor_in.strideB), wb_dst, wb_len)
    || (descriptor_in.flags[0] && ranges_overlap(descriptor_in.metadata_addr, 32'd64, wb_dst, wb_len)));
wire src_hits_c = c_valid && c_wb && (
       ranges_overlap(descriptor_in.srcA_addr, 32'd8 * 32'(descriptor_in.strideA), c_dst, c_len)
    || ranges_overlap(descriptor_in.srcB_addr, 32'd8 * 32'(descriptor_in.strideB), c_dst, c_len)
    || (descriptor_in.flags[0] && ranges_overlap(descriptor_in.metadata_addr, 32'd64, c_dst, c_len)));
assign wb_raw_hazard = src_hits_wb || src_hits_c;
`endif

//----------------------------------------------------------
// State Register
//----------------------------------------------------------

always_ff @(posedge clk)
begin

    if (rst)
    begin

        current_state <= SCHED_IDLE;

    end

    else
    begin

        current_state <= next_state;

    end

end

//----------------------------------------------------------
// Descriptor Register
//----------------------------------------------------------

always_ff @(posedge clk)
begin

    if (rst)
    begin

        descriptor_reg <= '0;

    end

    else if (current_state == SCHED_SELECT)
    begin

        descriptor_reg <= descriptor_in;

    end

end

//----------------------------------------------------------
// Selected Scheduler Register
//----------------------------------------------------------

always_ff @(posedge clk)
begin

    if (rst)
    begin

        active_scheduler <= SCHEDULER_DENSE;

    end

    else if (current_state == SCHED_SELECT)
    begin

        active_scheduler <= scheduler_mode;

    end

end

//----------------------------------------------------------
// Next-State Logic
//----------------------------------------------------------

always_comb
begin

    //------------------------------------------------------
    // Default
    //------------------------------------------------------

    next_state = current_state;

    case (current_state)

        //--------------------------------------------------
        // Wait for Descriptor Controller
        //--------------------------------------------------

        SCHED_IDLE:
        begin

            if (scheduler_start)
            begin

                next_state = SCHED_SELECT;

            end

        end

        //--------------------------------------------------
        // Select Dense/Sparse Scheduler
        //--------------------------------------------------

                SCHED_SELECT:
        begin
                        if (!wb_raw_hazard && (job_is_sparse ? sparse_load_ready : dense_load_ready))
                next_state = SCHED_START;

        end

        //--------------------------------------------------
        // Generate Start Pulse
        //--------------------------------------------------

        SCHED_START:
        begin

            next_state = SCHED_WAIT;

        end

        //--------------------------------------------------
        // Wait for Scheduler Completion
        //--------------------------------------------------

        SCHED_WAIT:
        begin

            if (active_scheduler == SCHEDULER_DENSE)
            begin

                        if (dense_error)
                next_state = SCHED_ERROR;
            else if (dense_loaded)
                next_state = SCHED_HANDOFF;

        end

            else
        begin

                        if (sparse_error)
                next_state = SCHED_ERROR;
            else if (sparse_loaded)
                next_state = SCHED_HANDOFF;

        end

        end

        //--------------------------------------------------
        // Write the 64 results back to memory
        //--------------------------------------------------

                SCHED_HANDOFF:
        begin
                        if (handoff)
                next_state = SCHED_COMPLETE;
        end

        //--------------------------------------------------
        // Job Finished
        //--------------------------------------------------

        SCHED_COMPLETE:
        begin

            next_state = SCHED_IDLE;

        end

        //--------------------------------------------------
        // Job Failed
        //--------------------------------------------------

        SCHED_ERROR:
        begin

            next_state = SCHED_IDLE;

        end

        //--------------------------------------------------
        // Safety
        //--------------------------------------------------

        default:
        begin

            next_state = SCHED_IDLE;

        end

    endcase

end

//----------------------------------------------------------
// Output Logic
//----------------------------------------------------------

always_comb
begin

    //------------------------------------------------------
    // Default Outputs
    //------------------------------------------------------

    scheduler_busy  = 1'b0;
    scheduler_done  = 1'b0;
    scheduler_error = 1'b0;

    dense_start  = 1'b0;
    sparse_start = 1'b0;

    case (current_state)

        //--------------------------------------------------
        // Idle
        //--------------------------------------------------

        SCHED_IDLE:
        begin

            // Default outputs already assigned

        end

        //--------------------------------------------------
        // Select Scheduler
        //--------------------------------------------------

        SCHED_SELECT:
        begin

            scheduler_busy = 1'b1;

        end

        //--------------------------------------------------
        // Generate One-Cycle Start Pulse
        //--------------------------------------------------

        SCHED_START:
        begin

            scheduler_busy = 1'b1;

            if (active_scheduler == SCHEDULER_DENSE)
                dense_start = 1'b1;
            else
                sparse_start = 1'b1;

        end

        //--------------------------------------------------
        // Wait for Scheduler
        //--------------------------------------------------

        SCHED_WAIT:
        begin

            scheduler_busy = 1'b1;

        end

        SCHED_HANDOFF:
        begin

            scheduler_busy = 1'b1;

        end

        //--------------------------------------------------
        // Completed
        //--------------------------------------------------

        SCHED_COMPLETE:
        begin

            scheduler_done = 1'b1;

        end

        //--------------------------------------------------
        // Error
        //--------------------------------------------------

        SCHED_ERROR:
        begin

            scheduler_error = 1'b1;

        end

        default:
        begin

            // Default outputs already assigned

        end

    endcase

end

endmodule