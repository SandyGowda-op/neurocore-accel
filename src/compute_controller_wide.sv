//==============================================================================
// compute_controller_wide : 8-lane version of compute_controller_pipelined
//   Build with -DWIDE_MAC (dense_subsystem_wrapper picks this module). Same
//   control / result ports, plus a wide read of scratchpad bank B.
//   One row of C per pass, 8 MAC lanes (one per output column): for k = 0..K-1
//   it reads A[i][k] (bank A, one word) and the whole row B[k][0..7] (bank B,
//   aligned 8-word read), and lane j accumulates A[i][k] * B[k][j].
//   Per row: 1 clear + K MAC slots. The row's 8 results are then sent out one
//   per cycle on the existing result port (8 cycles, within the next row's
//   K + 1 >= 8 slots). Requires cols == 8 and k_size >= 7 (one 8x8 tile).
//   Scratchpad read latency 2, as in the 1-lane controller.
//==============================================================================
`timescale 1ns/1ps
`default_nettype none
module compute_controller_wide #(
    parameter int DATA_WIDTH = 32,
    parameter int ACC_WIDTH  = 64,
    parameter int ADDR_WIDTH = 6
)(
    input  logic clk,
    input  logic rst,
    input  logic start,
    input  logic [ADDR_WIDTH-1:0] base_addr_a,
    input  logic [ADDR_WIDTH-1:0] base_addr_b,
    input  logic [15:0] stride_a,
    input  logic [15:0] stride_b,
    input  logic [15:0] rows,
    input  logic [15:0] cols,
    input  logic [15:0] k_size,
    output logic busy,
    output logic done,
    output logic                  spad_a_en,
    output logic [ADDR_WIDTH-1:0] spad_a_addr,
    input  logic [DATA_WIDTH-1:0] spad_a_rdata,
    output logic                  spad_b_en,
    output logic [ADDR_WIDTH-1:0] spad_b_addr,
    input  logic [DATA_WIDTH-1:0] spad_b_rdata,           // unused (narrow read)
    input  logic [8*DATA_WIDTH-1:0] spad_b_wide_rdata,    // B[k][0..7], word j at [32j +: 32]
    output logic                  result_valid,
    output logic [15:0]           result_row,
    output logic [15:0]           result_col,
    output logic signed [ACC_WIDTH-1:0] result_data,
    output logic [31:0] cycle_count,
    output logic [31:0] a_read_count,
    output logic [31:0] b_read_count,
    output logic [31:0] mac_count,
    output logic [31:0] output_count
);
    typedef enum logic [2:0] {G_IDLE, G_CLEAR, G_MAC, G_FINAL, G_DRAIN} gstate_t;
    gstate_t gs;
    logic [ADDR_WIDTH-1:0] base_a_r, base_b_r;
    logic [15:0] stride_a_r, stride_b_r, rows_r, k_size_r;
    logic [15:0] i, k, p_i;
    logic        have_prev;

    logic [31:0] calc_a, calc_b;
    always_comb begin
        calc_a = base_a_r + (i * stride_a_r) + k;
        calc_b = base_b_r + (k * stride_b_r);           // row k, column 0 (8-word aligned)
    end

    logic t_mac, t_clear, t_cap;
    always_comb begin
        t_mac = 1'b0; t_clear = 1'b0; t_cap = 1'b0;
        spad_a_en = 1'b0; spad_b_en = 1'b0;
        spad_a_addr = calc_a[ADDR_WIDTH-1:0];
        spad_b_addr = calc_b[ADDR_WIDTH-1:0];
        case (gs)
            G_CLEAR: begin t_clear = 1'b1; t_cap = have_prev; end
            G_MAC:   begin t_mac = 1'b1; spad_a_en = 1'b1; spad_b_en = 1'b1; end
            G_FINAL: begin t_clear = 1'b1; t_cap = 1'b1; end
            default: ;
        endcase
    end

    // token pipeline aligned with the 2-cycle scratchpad read latency
    logic m1, c1, cap1, m2, c2, cap2;
    logic [15:0] r1, r2;
    always_ff @(posedge clk) begin
        if (rst) begin
            m1 <= 0; c1 <= 0; cap1 <= 0; m2 <= 0; c2 <= 0; cap2 <= 0; r1 <= 0; r2 <= 0;
        end else begin
            m1 <= t_mac; c1 <= t_clear; cap1 <= t_cap; r1 <= p_i;
            m2 <= m1;    c2 <= c1;      cap2 <= cap1;  r2 <= r1;
        end
    end

    function automatic logic signed [2*DATA_WIDTH-1:0] mul(input logic signed [DATA_WIDTH-1:0] x,
                                                            input logic signed [DATA_WIDTH-1:0] y);
        logic signed [2*DATA_WIDTH-1:0] xe, ye;
        xe = x; ye = y;
        mul = xe * ye;
    endfunction

    // 8 lanes; on a capturing clear the finished row moves to the output buffer
    logic signed [ACC_WIDTH-1:0] acc  [0:7];
    logic signed [ACC_WIDTH-1:0] obuf [0:7];
    logic [15:0] o_row;
    logic [3:0]  o_cnt;                                   // results still to send (0..8)
    always_ff @(posedge clk) begin
        if (rst) begin
            for (int j = 0; j < 8; j++) begin acc[j] <= '0; obuf[j] <= '0; end
            o_row <= '0; o_cnt <= '0;
            result_valid <= 1'b0; result_row <= '0; result_col <= '0; result_data <= '0;
        end else begin
            result_valid <= 1'b0;
            if (o_cnt != 0) begin
                result_valid <= 1'b1;
                result_row   <= o_row;
                result_col   <= 16'(8 - o_cnt);
                result_data  <= obuf[8 - o_cnt];
                o_cnt        <= o_cnt - 4'd1;
            end
            if (c2) begin
                if (cap2) begin
                    for (int j = 0; j < 8; j++) obuf[j] <= acc[j];
                    o_row <= r2; o_cnt <= 4'd8;
                end
                for (int j = 0; j < 8; j++) acc[j] <= '0;
            end else if (m2) begin
                for (int j = 0; j < 8; j++)
                    acc[j] <= acc[j] + mul($signed(spad_a_rdata), $signed(spad_b_wide_rdata[32*j +: 32]));
            end
        end
    end

    // generator
    logic [3:0] fin_sh;
    logic       drain_done;
    always_ff @(posedge clk) begin
        if (rst) begin
            gs <= G_IDLE; i <= 0; k <= 0; p_i <= 0; have_prev <= 0;
            base_a_r <= 0; base_b_r <= 0; stride_a_r <= 0; stride_b_r <= 0; rows_r <= 0; k_size_r <= 0;
            fin_sh <= 0;
        end else begin
            fin_sh <= {fin_sh[2:0], (gs == G_FINAL)};
            case (gs)
                G_IDLE: if (start) begin
                    base_a_r <= base_addr_a; base_b_r <= base_addr_b;
                    stride_a_r <= stride_a;  stride_b_r <= stride_b;
                    rows_r <= rows; k_size_r <= k_size;
                    i <= 0; k <= 0; have_prev <= 0;
                    gs <= G_CLEAR;
                end
                G_CLEAR: begin k <= 0; gs <= G_MAC; end
                G_MAC: begin
                    if (k == k_size_r - 1) begin
                        p_i <= i; have_prev <= 1'b1;
                        if (i == rows_r - 1) gs <= G_FINAL;
                        else begin i <= i + 1'b1; gs <= G_CLEAR; end
                    end else k <= k + 1'b1;
                end
                G_FINAL: gs <= G_DRAIN;
                // done once the last row's 8 results have been sent
                G_DRAIN: if (drain_done) gs <= G_IDLE;
                default: gs <= G_IDLE;
            endcase
        end
    end
    // last row: captured 3 cycles after FINAL, sent over the next 8 cycles
    assign drain_done = (gs == G_DRAIN) && (fin_sh == 0) && (o_cnt == 0) && !c1 && !c2;
    assign done = drain_done;
    assign busy = (gs != G_IDLE) && !drain_done;

    always_ff @(posedge clk) begin
        if (rst) begin
            cycle_count <= 0; a_read_count <= 0; b_read_count <= 0; mac_count <= 0; output_count <= 0;
        end else begin
            if (gs != G_IDLE) cycle_count <= cycle_count + 1;
            if (spad_a_en) a_read_count <= a_read_count + 1;
            if (spad_b_en) b_read_count <= b_read_count + 8;
            if (m2)        mac_count    <= mac_count + 8;
            if (result_valid) output_count <= output_count + 1;
        end
    end

    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && gs == G_IDLE && start && (cols != 16'd8 || k_size < 16'd7))
            $error("compute_controller_wide: needs cols == 8 and k_size >= 7 (got %0d, %0d)", cols, k_size);
    // synthesis translate_on
endmodule
`default_nettype wire
