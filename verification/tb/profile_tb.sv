//==============================================================================
// profile_tb : where a job's cycles go (one dense, one 2:4 job, with write-back)
//   Buckets every cycle: descriptor fetch, dispatch, DMA, compute, sequencing,
//   write-back. Pass: the DMA moves a beat in < 2 cycles on average, and the
//   compute start-up (sequencing) is <= 8 cycles for both job types.
//   Negative controls (must FAIL): -DSPAD_SERIAL_WRITE (3 cycles per beat),
//   -DSPARSE_READBACK (2:4 operands copied from the scratchpads, 69 cycles).
//   (Harness below is shared with accumulate_tb.)
//==============================================================================
// accumulate_tb : FLAG_ACCUMULATE (dst += A x B), K split into tiles
//
//   One 8x32 by 32x8 product, split into 4 K-tiles of 8, run as 4 descriptors
//   that alternate dense, 2:4 sparse, dense, 2:4 sparse and all add into the
//   same dst. dst starts with a random full-range 32-bit bias D, so
//       dst = D + A0*B0 + A1*B1 + A2*B2 + A3*B3      (mod 2^32)
//   Checks: dst after each tile (running sum), FMAC read = that tile's own
//   product, cycles of an accumulate job = cycles of a write-back job.
//   Tile 0 sets only FLAG_ACCUMULATE (no FLAG_WRITEBACK): accumulate implies
//   write-back. Golden is computed here.
//   Negative control: -DNO_ACCUMULATE -> must FAIL.   +SEED=<n> (default 1).
//==============================================================================
`timescale 1ns/1ps
import descriptor_pkg::*;
import dma_pkg::*;

module profile_tb;
    localparam time CLK_PERIOD = 10ns;
    logic clk = 1'b0, rst = 1'b1;
    always #(CLK_PERIOD/2) clk = ~clk;

    logic run = 1'b0;
    logic [DESC_INDEX_WIDTH-1:0] job_index_in = '0;
    logic [5:0] result_read_index_in = '0;
    logic signed [63:0] result_read_data_out;
    logic all_done, any_error;
    logic cpu_we = 1'b0;
    logic [DESC_INDEX_WIDTH-1:0] cpu_desc_idx = '0;
    logic [WORD_COUNTER_WIDTH-1:0] cpu_word_offset = '0;
    descriptor_mem_word_t cpu_wdata = '0;
    logic dd_valid; logic [15:0] dd_row, dd_col; logic signed [63:0] dd_data; logic [31:0] dd_mac;
    logic signed [63:0] ds_result [0:7][0:7]; logic [31:0] ds_mac;
    logic [DESC_INDEX_WIDTH-1:0] cur_job; job_status_t jstat; logic fetch_busy;

    accelerator_top #(.NUM_JOBS(2), .VERBOSE(1'b0)) dut (
        .clk(clk), .rst(rst), .run(run), .job_index_in(job_index_in),
        .all_done(all_done), .any_error(any_error),
        .cpu_we(cpu_we), .cpu_desc_idx(cpu_desc_idx),
        .cpu_word_offset(cpu_word_offset), .cpu_wdata(cpu_wdata),
        .debug_dense_result_valid(dd_valid), .debug_dense_result_row(dd_row),
        .debug_dense_result_col(dd_col), .debug_dense_result_data(dd_data),
        .debug_dense_mac_count(dd_mac),
        .debug_sparse_result(ds_result), .debug_sparse_mac_count(ds_mac),
        .result_read_index_in(result_read_index_in),
        .result_read_data_out(result_read_data_out),
        .debug_current_job_index(cur_job), .debug_job_status(jstat),
        .desc_fetch_busy(fetch_busy),
        .shm_rd_addr(32'h0), .shm_rd_data(), .shm_wr_en(1'b0), .shm_wr_addr(32'h0), .shm_wr_data(32'h0));

    // ---------------------------------------------------------------- layout
    // Everything in one area of the shared memory; both engines reach all of it.
    localparam logic [31:0] BASE = 32'h1000_0000;
    localparam int OFF_T   = 'h2000;     // tile t operands at OFF_T + t*0x400: A +0, B +0x100, M +0x200
    localparam int OFF_DST = 'h3000;
    localparam int NT = 4;

    integer errors = 0, seed = 1, seed_arg = 1;

    task automatic poke(input integer off, input logic [31:0] v);
        for (int i = 0; i < 4; i++) dut.u_scheduler_engine.u_shared_memory.memory[off + i] = v[i*8 +: 8];
    endtask
    function automatic logic [31:0] peek(input integer off);
        logic [31:0] w;
        for (int i = 0; i < 4; i++) w[i*8 +: 8] = dut.u_scheduler_engine.u_shared_memory.memory[off + i];
        return w;
    endfunction

    task automatic write_word(input logic [DESC_INDEX_WIDTH-1:0] idx,
                              input logic [WORD_COUNTER_WIDTH-1:0] off, input descriptor_mem_word_t d);
        @(posedge clk); cpu_we <= 1'b1; cpu_desc_idx <= idx; cpu_word_offset <= off; cpu_wdata <= d;
        @(posedge clk); cpu_we <= 1'b0;
    endtask
    task automatic load_desc(input logic [DESC_INDEX_WIDTH-1:0] idx, input integer t,
                             input bit sparse, input logic [7:0] fl);
        integer o;
        o = OFF_T + t * 'h400;
        write_word(idx, DESC_WORD_SRCA,      BASE + o);
        write_word(idx, DESC_WORD_SRCB,      BASE + o + 'h100);
        write_word(idx, DESC_WORD_METADATA,  sparse ? BASE + o + 'h200 : 32'h0);
        write_word(idx, DESC_WORD_DST,       BASE + OFF_DST);
        write_word(idx, DESC_WORD_ROWS_COLS, {16'd8, 16'd8});
        write_word(idx, DESC_WORD_K_STRIDEA, {16'd8, 16'd32});
        write_word(idx, DESC_WORD_STRIDEB_C, {16'd32, 16'd32});
        write_word(idx, DESC_WORD_FLAGS,     {16'd0, 8'd4, fl | {7'd0, sparse}});
    endtask

    integer last_cycles;
    task automatic run_job(input logic [DESC_INDEX_WIDTH-1:0] idx);
        time t0;
        t0 = $time;
        job_index_in <= idx; run <= 1'b1;
        @(posedge clk); run <= 1'b0;
        wait (all_done);
        last_cycles = ($time - t0) / CLK_PERIOD;
        if (any_error) begin errors++; $display("  [FAIL] any_error on descriptor %0d", idx); end
        repeat (2) @(posedge clk);
    endtask

    // ---------------------------------------------------------------- operands + golden
    integer Ae [0:63], Ac [0:31], M [0:15], B [0:63];
    logic signed [63:0] P [0:63];          // this tile's product
    logic [31:0] RUN [0:63];               // expected dst (running sum, mod 2^32)

    function automatic integer rnd();
        rnd = $signed($urandom_range(254, 0)) - 127;
    endfunction
    task automatic meta_decode(input integer m, output integer i0, output integer i1);
        case (m)
            0: begin i0 = 0; i1 = 1; end   1: begin i0 = 0; i1 = 2; end
            2: begin i0 = 0; i1 = 3; end   3: begin i0 = 1; i1 = 2; end
            4: begin i0 = 1; i1 = 3; end   default: begin i0 = 2; i1 = 3; end
        endcase
    endtask

    // make tile t's operands, write them to memory, compute its product P
    task automatic make_tile(input integer t, input bit sp);
        integer o, r, g, i0, i1;
        logic signed [63:0] acc;
        o = OFF_T + t * 'h400;
        for (int k = 0; k < 64; k++) begin B[k] = rnd(); poke(o + 'h100 + 4*k, B[k]); end
        if (sp) begin
            for (int k = 0; k < 64; k++) Ae[k] = 0;
            for (int k = 0; k < 32; k++) begin Ac[k] = rnd(); poke(o + 4*k, Ac[k]); end
            for (int k = 0; k < 16; k++) begin M[k] = $urandom_range(5, 0); poke(o + 'h200 + 4*k, M[k]); end
            for (r = 0; r < 8; r++) for (g = 0; g < 2; g++) begin
                meta_decode(M[r*2 + g], i0, i1);
                Ae[r*8 + g*4 + i0] = Ac[r*4 + g*2]; Ae[r*8 + g*4 + i1] = Ac[r*4 + g*2 + 1];
            end
        end else
            for (int k = 0; k < 64; k++) begin Ae[k] = rnd(); poke(o + 4*k, Ae[k]); end
        for (r = 0; r < 8; r++) for (int c = 0; c < 8; c++) begin
            acc = 0;
            for (int k = 0; k < 8; k++) acc += $signed(Ae[r*8 + k]) * $signed(B[k*8 + c]);
            P[r*8 + c] = acc;
        end
    endtask

    task automatic expect_fmac(input string what);
        integer bad = 0;
        for (int i = 0; i < 64; i++) begin
            result_read_index_in = i[5:0]; #1;
            if (result_read_data_out !== P[i]) begin
                bad++; if (bad <= 3) $display("  [FAIL] %s C[%0d] exp %0d got %0d", what, i, P[i], result_read_data_out);
            end
        end
        errors += bad;
        $display("  %-52s %0d/64 match", what, 64 - bad);
    endtask
    task automatic expect_dst(input string what);
        integer bad = 0;
        logic [31:0] got;
        for (int i = 0; i < 64; i++) begin
            got = peek(OFF_DST + (i / 8) * 32 + (i % 8) * 4);
            if (got !== RUN[i]) begin
                bad++; if (bad <= 3) $display("  [FAIL] %s word %0d exp %08h got %08h", what, i, RUN[i], got);
            end
        end
        errors += bad;
        $display("  %-52s %0d/64 match", what, 64 - bad);
    endtask


    // ---------------------------------------------------------------- phase profiler
    // Every cycle of a job is put in exactly one bucket.
    integer prof [0:9];
    integer beats, req_cyc;
    integer sq [0:7];
    integer perr = 0;
    integer te [0:7]; integer spw, fifo_max;
    reg profiling = 0;
    localparam P_FETCH = 0, P_DISPATCH = 1, P_XFER = 2, P_COMPUTE = 3, P_SEQ = 4, P_WB = 5, P_DONE = 6;
    wire [2:0] st = dut.u_scheduler_engine.current_state;
    // transfer-engine state histogram while the DMA phase runs (dense subsystem)
    always @(posedge clk) if (profiling && !dut.u_scheduler_engine.job_is_sparse && st == 3'd3) begin
        te[dut.u_scheduler_engine.u_dense_subsystem.u_transfer_engine.state] = te[dut.u_scheduler_engine.u_dense_subsystem.u_transfer_engine.state] + 1;
    end
    always @(posedge clk) if (profiling) begin
        if (dut.u_scheduler_engine.u_dense_subsystem.mem_rvalid === 1'b1 ||
            dut.u_scheduler_engine.u_sparse_subsystem.mem_rvalid === 1'b1) beats = beats + 1;
        // One job at a time: load stage (scheduler states), then the compute
        // stage (c_valid), then the background write-back.
        if (fetch_busy)                         prof[P_FETCH]    = prof[P_FETCH] + 1;   // descriptor fetch / validate
        else if (st == 3'd1 || st == 3'd2)      prof[P_DISPATCH] = prof[P_DISPATCH] + 1;
        else if (st == 3'd3)                    prof[P_XFER]     = prof[P_XFER] + 1;     // load: DMA into a buffer
        else if (dut.u_scheduler_engine.c_valid && !dut.u_scheduler_engine.c_finished) begin
            if (dut.u_scheduler_engine.c_sparse) begin
                if (dut.u_scheduler_engine.u_sparse_subsystem.cstate == 2) prof[P_COMPUTE] = prof[P_COMPUTE] + 1;
                else begin prof[P_SEQ] = prof[P_SEQ] + 1; sq[dut.u_scheduler_engine.u_sparse_subsystem.cstate] = sq[dut.u_scheduler_engine.u_sparse_subsystem.cstate] + 1; end
            end else begin
                if (dut.u_scheduler_engine.u_dense_subsystem.u_dense_scheduler.comp_busy_q) prof[P_COMPUTE] = prof[P_COMPUTE] + 1;
                else prof[P_SEQ] = prof[P_SEQ] + 1;
            end
        end
        else if (st == 3'd4 || st == 3'd6)      prof[P_SEQ]      = prof[P_SEQ] + 1;      // hand-off to the compute stage
        else if (dut.u_scheduler_engine.wb_active) prof[P_WB]    = prof[P_WB] + 1;
        else prof[P_DONE] = prof[P_DONE] + 1;
    end

    task automatic profile(input string what, input logic [DESC_INDEX_WIDTH-1:0] idx);
        integer tot;
        for (int i = 0; i < 10; i++) prof[i] = 0;
        beats = 0; for (int i = 0; i < 8; i++) begin sq[i] = 0; te[i] = 0; end
        job_index_in <= idx; run <= 1'b1; profiling = 1;
        @(posedge clk); run <= 1'b0;
        wait (all_done); @(posedge clk); profiling = 0;
        tot = 0; for (int i = 0; i < 7; i++) tot += prof[i];
        if (prof[P_SEQ] > 8) begin
            perr++; $display("  [FAIL] %s compute start-up: %0d cycles (needs <= 8)", what, prof[P_SEQ]);
        end
        if (prof[P_XFER] >= 2 * beats) begin
            perr++; $display("  [FAIL] %s DMA: %0d cycles for %0d beats (needs < 2 per beat)", what, prof[P_XFER], beats);
        end
        $display("PROFILE %-6s total %4d | fetch+validate %3d | dispatch %2d | DMA transfer %3d (%0d beats of 8 B) | compute %3d | sequencing %2d | write-back %2d | completion %2d",
                 what, tot, prof[P_FETCH], prof[P_DISPATCH], prof[P_XFER], beats, prof[P_COMPUTE], prof[P_SEQ], prof[P_WB], prof[P_DONE]);
        if (what == "dense") $display("  dense transfer engine: IDLE %0d REQUEST %0d WAIT_ACCEPT %0d WAIT_DATA %0d COMPLETE %0d", te[0], te[1], te[2], te[3], te[4]);
        $display("  sparse compute-side states in 'sequencing': C_IDLE %0d C_START %0d C_DONE %0d", sq[0], sq[1], sq[3]);
        repeat (3) @(posedge clk);
    endtask

    initial begin
        seed = 1; void'($urandom(seed));
        repeat (5) @(posedge clk); rst = 1'b0; repeat (3) @(posedge clk);
        make_tile(0, 1'b0); load_desc(7'd10, 0, 1'b0, 8'h40);
        make_tile(1, 1'b1); load_desc(7'd11, 1, 1'b1, 8'h40);
        repeat (2) @(posedge clk);
        profile("dense", 7'd10);
        profile("sparse", 7'd11);
`ifdef SPAD_SERIAL_WRITE
        $display("PROFILE: negative-control build (-DSPAD_SERIAL_WRITE)");
`endif
`ifdef SPARSE_READBACK
        $display("PROFILE: negative-control build (-DSPARSE_READBACK)");
`endif
        if (perr == 0) $display("PROFILE RESULT: PASS"); else $display("PROFILE RESULT: FAIL");
        $finish;
    end
    initial begin #(CLK_PERIOD * 100000); $display("PROFILE TIMEOUT"); $finish; end
endmodule
