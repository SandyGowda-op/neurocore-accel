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

module accumulate_tb;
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

    // flags: bit 0 sparse (added in load_desc), bit 4 accumulate, bit 6 write-back
    localparam logic [7:0] F_ACC = 8'h10, F_WB = 8'h40;
    function automatic bit tile_sparse(input integer t); tile_sparse = t[0]; endfunction

    integer cyc_acc [0:NT-1];
    integer cyc_wb;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        seed_arg = seed;
        void'($urandom(seed));
        repeat (5) @(posedge clk); rst = 1'b0; repeat (3) @(posedge clk);
`ifdef NO_ACCUMULATE
        $display("ACCUMULATE: negative-control build (-DNO_ACCUMULATE)");
`endif
        // bias: full-range 32-bit values, so the sums wrap
        for (int i = 0; i < 64; i++) begin
            RUN[i] = $urandom; poke(OFF_DST + (i / 8) * 32 + (i % 8) * 4, RUN[i]);
        end
        $display("---- K = 32 as 4 tiles: dense, sparse, dense, sparse (seed %0d) ----", seed_arg);
        for (int t = 0; t < NT; t++) begin
            make_tile(t, tile_sparse(t));
            // tile 0: accumulate only (implies write-back); others: accumulate + write-back
            load_desc(7'd10 + t, t, tile_sparse(t), (t == 0) ? F_ACC : (F_ACC | F_WB));
            repeat (2) @(posedge clk);
            run_job(7'd10 + t); cyc_acc[t] = last_cycles;
            for (int i = 0; i < 64; i++) RUN[i] = RUN[i] + P[i][31:0];
            expect_fmac($sformatf("tile %0d (%s): FMAC read = this tile's product", t, tile_sparse(t) ? "sparse" : "dense "));
            expect_dst ($sformatf("tile %0d: dst = bias + tiles 0..%0d", t, t));
        end
        // same last tile again with plain write-back: dst = P3 only; cycles must match
        load_desc(7'd20, NT - 1, tile_sparse(NT-1), F_WB);
        repeat (2) @(posedge clk);
        run_job(7'd20); cyc_wb = last_cycles;
        for (int i = 0; i < 64; i++) RUN[i] = P[i][31:0];
        expect_dst("write-back without accumulate overwrites dst");
        $display("  cycles: dense acc %0d | sparse acc %0d | sparse plain write-back %0d",
                 cyc_acc[2], cyc_acc[3], cyc_wb);
        if (cyc_acc[3] != cyc_wb) begin
            errors++; $display("  [FAIL] accumulate costs %0d extra cycles", cyc_acc[3] - cyc_wb);
        end
        $display("ACCUMULATE: %0d errors", errors);
        if (errors == 0) $display("ACCUMULATE: PASS"); else $display("ACCUMULATE: FAIL");
        $finish;
    end

    initial begin #(CLK_PERIOD * 200000); $display("ACCUMULATE: TIMEOUT"); $finish; end
endmodule
