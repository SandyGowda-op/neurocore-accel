//==============================================================================
// writeback_tb : result write-back (FLAG_WRITEBACK) and layer chaining
//
//   Dense, then sparse 2:4, each in its own subsystem memory:
//     job "plain" : C0 = A0 x B0 without the flag  -> dst memory must stay untouched
//     job "wb"    : C0 = A0 x B0 with FLAG_WRITEBACK -> dst holds C0 (low 32 bits,
//                   row-major, strideC = 32 B), FMAC-read results still = C0
//     job "chain" : C1 = A1 x C0, with srcB pointing at dst -> the accelerator
//                   consumes its own previous output; no CPU involvement
//   Golden is computed here from the operands this TB writes into memory.
//   Negative control: compile with -DNO_WRITEBACK -> must FAIL.
//   +SEED=<n> picks the random operands (default 1).
//==============================================================================
`timescale 1ns/1ps
import descriptor_pkg::*;
import dma_pkg::*;

module writeback_tb;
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
        .desc_fetch_busy(fetch_busy));

    // ---------------------------------------------------------------- layout
    localparam logic [31:0] BASE = 32'h1000_0000;
    localparam int OFF_A0 = 'h1000, OFF_B0 = 'h1100, OFF_M0 = 'h1200, OFF_DST = 'h1400,
                   OFF_A1 = 'h1600, OFF_M1 = 'h1700;
    localparam logic [31:0] SENTINEL = 32'hDEAD_BEEF;

    integer errors = 0, seed = 1, seed_arg = 1;

    // ---------------------------------------------------------------- memory access
    // One shared memory now. Dense operands go in the dense region (+0x1_0000),
    // sparse operands in the sparse region (+0x0); the dst buffer follows the job.
    function automatic integer region(input bit sp);
        region = sp ? 0 : 'h1_0000;
    endfunction
    task automatic poke(input bit sp, input integer off, input logic [31:0] v);
        for (int i = 0; i < 4; i++)
            dut.u_scheduler_engine.u_shared_memory.memory[region(sp) + off + i] = v[i*8 +: 8];
    endtask
    function automatic logic [31:0] peek(input bit sp, input integer off);
        logic [31:0] w;
        for (int i = 0; i < 4; i++)
            w[i*8 +: 8] = dut.u_scheduler_engine.u_shared_memory.memory[region(sp) + off + i];
        return w;
    endfunction

    // ---------------------------------------------------------------- descriptors
    task automatic write_word(input logic [DESC_INDEX_WIDTH-1:0] idx,
                              input logic [WORD_COUNTER_WIDTH-1:0] off, input descriptor_mem_word_t d);
        @(posedge clk); cpu_we <= 1'b1; cpu_desc_idx <= idx; cpu_word_offset <= off; cpu_wdata <= d;
        @(posedge clk); cpu_we <= 1'b0;
    endtask
    task automatic load_desc(input logic [DESC_INDEX_WIDTH-1:0] idx,
                             input integer a, input integer b, input integer m, input integer dst,
                             input bit sparse, input bit wb);
        write_word(idx, DESC_WORD_SRCA,      BASE + a);
        write_word(idx, DESC_WORD_SRCB,      BASE + b);
        write_word(idx, DESC_WORD_METADATA,  sparse ? BASE + m : 32'h0);
        write_word(idx, DESC_WORD_DST,       BASE + dst);
        write_word(idx, DESC_WORD_ROWS_COLS, {16'd8, 16'd8});
        write_word(idx, DESC_WORD_K_STRIDEA, {16'd8, 16'd32});
        write_word(idx, DESC_WORD_STRIDEB_C, {16'd32, 16'd32});
        write_word(idx, DESC_WORD_FLAGS,     {16'd0, 8'd4, 1'b0, wb, 5'd0, sparse});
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
    integer A0e [0:63], A1e [0:63], B0 [0:63];          // dense views (A expanded for sparse)
    integer A0c [0:31], A1c [0:31], M0 [0:15], M1 [0:15];
    logic signed [63:0] C0 [0:63], C1 [0:63];
    logic signed [31:0] C0w [0:63];                     // C0 as written back (low 32 bits)

    function automatic integer rnd();          // small signed operands, no overflow in C1
        rnd = $signed($urandom_range(40, 0)) - 20;
    endfunction
    task automatic meta_decode(input integer m, output integer i0, output integer i1);
        case (m)
            0: begin i0 = 0; i1 = 1; end   1: begin i0 = 0; i1 = 2; end
            2: begin i0 = 0; i1 = 3; end   3: begin i0 = 1; i1 = 2; end
            4: begin i0 = 1; i1 = 3; end   default: begin i0 = 2; i1 = 3; end
        endcase
    endtask
    // Icarus does not pass unpacked arrays to tasks, so this works on the module arrays
    task automatic compute_golden(input bit sp);
        integer r, g, i0, i1;
        logic signed [63:0] acc;
        if (sp) begin
            for (int k = 0; k < 64; k++) begin A0e[k] = 0; A1e[k] = 0; end
            for (r = 0; r < 8; r++) for (g = 0; g < 2; g++) begin
                meta_decode(M0[r*2 + g], i0, i1);
                A0e[r*8 + g*4 + i0] = A0c[r*4 + g*2]; A0e[r*8 + g*4 + i1] = A0c[r*4 + g*2 + 1];
                meta_decode(M1[r*2 + g], i0, i1);
                A1e[r*8 + g*4 + i0] = A1c[r*4 + g*2]; A1e[r*8 + g*4 + i1] = A1c[r*4 + g*2 + 1];
            end
        end
        for (r = 0; r < 8; r++) for (int c = 0; c < 8; c++) begin
            acc = 0;
            for (int k = 0; k < 8; k++) acc += $signed(A0e[r*8 + k]) * $signed(B0[k*8 + c]);
            C0[r*8 + c] = acc;
        end
        for (int k = 0; k < 64; k++) C0w[k] = C0[k][31:0];          // what write-back stores
        for (r = 0; r < 8; r++) for (int c = 0; c < 8; c++) begin
            acc = 0;
            for (int k = 0; k < 8; k++) acc += $signed(A1e[r*8 + k]) * $signed(C0w[k*8 + c]);
            C1[r*8 + c] = acc;
        end
    endtask

    // ---------------------------------------------------------------- checks
    task automatic expect_results(input string what, input integer which);   // 0: C0, 1: C1
        integer bad = 0;
        logic signed [63:0] g;
        for (int i = 0; i < 64; i++) begin
            result_read_index_in = i[5:0]; #1;
            g = which ? C1[i] : C0[i];
            if (result_read_data_out !== g) begin
                bad++; if (bad <= 3) $display("  [FAIL] %s C[%0d] exp %0d got %0d", what, i, g, result_read_data_out);
            end
        end
        errors += bad;
        $display("  %-48s %0d/64 match", what, 64 - bad);
    endtask
    task automatic expect_memory(input string what, input bit sp, input bit want_written);
        integer bad = 0;
        logic [31:0] got, exp;
        for (int i = 0; i < 64; i++) begin
            got = peek(sp, OFF_DST + (i / 8) * 32 + (i % 8) * 4);
            exp = want_written ? C0w[i] : SENTINEL;
            if (got !== exp) begin
                bad++; if (bad <= 3) $display("  [FAIL] %s word %0d exp %08h got %08h", what, i, exp, got);
            end
        end
        errors += bad;
        $display("  %-48s %0d/64 match", what, 64 - bad);
    endtask

    // ---------------------------------------------------------------- one path
    task automatic run_path(input bit sp, input logic [DESC_INDEX_WIDTH-1:0] d0);
        integer cyc_plain, cyc_wb, cyc_chain;
        string tag;
        tag = sp ? "sparse" : "dense";
        // operands
        for (int k = 0; k < 64; k++) B0[k] = rnd();
        if (sp) begin
            for (int k = 0; k < 32; k++) begin A0c[k] = rnd(); A1c[k] = rnd(); end
            for (int k = 0; k < 16; k++) begin M0[k] = $urandom_range(5, 0); M1[k] = $urandom_range(5, 0); end
            for (int k = 0; k < 32; k++) begin poke(1, OFF_A0 + 4*k, A0c[k]); poke(1, OFF_A1 + 4*k, A1c[k]); end
            for (int k = 0; k < 16; k++) begin poke(1, OFF_M0 + 4*k, M0[k]);  poke(1, OFF_M1 + 4*k, M1[k]);  end
        end else begin
            for (int k = 0; k < 64; k++) begin A0e[k] = rnd(); A1e[k] = rnd(); end
            for (int k = 0; k < 64; k++) begin poke(0, OFF_A0 + 4*k, A0e[k]); poke(0, OFF_A1 + 4*k, A1e[k]); end
        end
        for (int k = 0; k < 64; k++) begin poke(sp, OFF_B0 + 4*k, B0[k]); poke(sp, OFF_DST + 4*k, SENTINEL); end
        compute_golden(sp);
        $display("  operands: B0[0..3] = %0d %0d %0d %0d  (seed %0d)", B0[0], B0[1], B0[2], B0[3], seed_arg);

        begin : descs
            integer R;
            R = region(sp);
            load_desc(d0,     R + OFF_A0, R + OFF_B0,  R + OFF_M0, R + OFF_DST, sp, 1'b0);   // plain
            load_desc(d0 + 1, R + OFF_A0, R + OFF_B0,  R + OFF_M0, R + OFF_DST, sp, 1'b1);   // with write-back
            load_desc(d0 + 2, R + OFF_A1, R + OFF_DST, R + OFF_M1, R + 'h1800,  sp, 1'b0);   // consumes dst as B
        end
        repeat (3) @(posedge clk);

        $display("---- %s ----", tag);
        run_job(d0);     cyc_plain = last_cycles;
        expect_results({tag, ": C0 without write-back (FMAC read)"}, 0);
        expect_memory ({tag, ": dst untouched without the flag"}, sp, 1'b0);
        run_job(d0 + 1); cyc_wb = last_cycles;
        expect_results({tag, ": C0 with write-back (FMAC read)"}, 0);
        expect_memory ({tag, ": dst holds C0 after write-back"}, sp, 1'b1);
        run_job(d0 + 2); cyc_chain = last_cycles;
        expect_results({tag, ": C1 = A1 x C0 read from memory"}, 1);
        $display("  cycles: plain %0d | with write-back %0d (+%0d) | chained job %0d",
                 cyc_plain, cyc_wb, cyc_wb - cyc_plain, cyc_chain);
    endtask

    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        seed_arg = seed;
        void'($urandom(seed));   // seeds the generator (Icarus updates `seed` in place)
        repeat (5) @(posedge clk); rst = 1'b0; repeat (3) @(posedge clk);
`ifdef NO_WRITEBACK
        $display("WRITEBACK: negative-control build (-DNO_WRITEBACK)");
`endif
        run_path(1'b0, 7'd10);
        run_path(1'b1, 7'd20);
        $display("WRITEBACK: %0d errors", errors);
        if (errors == 0) $display("WRITEBACK: PASS"); else $display("WRITEBACK: FAIL");
        $finish;
    end

    initial begin #(CLK_PERIOD * 200000); $display("WRITEBACK: TIMEOUT"); $finish; end
endmodule
