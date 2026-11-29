//==============================================================================
// sparse_compute_8x8_wide : 8-lane version of sparse_compute_8x8_controller
//   Same ports and result layout. Build with -DWIDE_MAC (the 2:4 datapath
//   wrapper picks this module instead). One row of C per pass: for each of the
//   4 kept A values of the row, 8 MAC lanes (one per output column) multiply it
//   by the matching row of B. Per row: 1 clear + 4 MAC cycles -> 5 cycles per
//   8 outputs (the 1-lane controller: 5 cycles per output).
//   The whole row of results is stored in the clear cycle after its last MAC.
//   Names state / CLR / FINAL / prev_row / prev_col / have_prev match the
//   1-lane module (the scheduler's result-overwrite check reads them).
//==============================================================================
`timescale 1ns/1ps
`default_nettype none
module sparse_compute_8x8_wide #(
    parameter int DATA_WIDTH = 32,
    parameter int ACC_WIDTH  = 64
)(
    input  logic clk,
    input  logic rst,
    input  logic start,
    output logic busy,
    output logic done,
    input  logic signed [DATA_WIDTH-1:0] sparse_a [0:7][0:3],
    input  logic signed [DATA_WIDTH-1:0] b        [0:7][0:7],
    input  logic [2:0]                   metadata [0:7][0:1],
    output logic signed [ACC_WIDTH-1:0]  result   [0:7][0:7],
    output logic [15:0]                  mac_count
);
    typedef enum logic [2:0] { IDLE, CLR, MAC, FINAL, COMPLETE } state_t;
    state_t state;
    logic [2:0] current_row, prev_row;
    wire  [2:0] prev_col = 3'd7;             // a row is stored whole: its last index
    logic [1:0] m;
    logic       have_prev;

    logic [3:0] metadata_enable_mask;
    logic [1:0] metadata_index0, metadata_index1;
    metadata_decoder u_metadata_decoder (
        .metadata    (metadata[current_row][m[1]]),
        .enable_mask (metadata_enable_mask),
        .index0      (metadata_index0),
        .index1      (metadata_index1)
    );
    wire [2:0] logical_k = {m[1], (m[0] ? metadata_index1 : metadata_index0)};

    // full-width signed product, as mac_unit forms it
    function automatic logic signed [2*DATA_WIDTH-1:0] mul(input logic signed [DATA_WIDTH-1:0] x,
                                                            input logic signed [DATA_WIDTH-1:0] y);
        logic signed [2*DATA_WIDTH-1:0] xe, ye;
        xe = x; ye = y;
        mul = xe * ye;
    endfunction
    logic signed [ACC_WIDTH-1:0] acc [0:7];
    wire  signed [DATA_WIDTH-1:0] a_val = sparse_a[current_row][m];

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE; current_row <= '0; prev_row <= '0; m <= '0; have_prev <= 1'b0;
            busy <= 1'b0; done <= 1'b0; mac_count <= '0;
            for (int r = 0; r < 8; r++) begin
                acc[r] <= '0;
                for (int c = 0; c < 8; c++) result[r][c] <= '0;
            end
        end else begin
            done <= 1'b0;
            case (state)
                IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        busy <= 1'b1; current_row <= '0; m <= '0; have_prev <= 1'b0; mac_count <= '0;
                        state <= CLR;
                    end
                end
                CLR: begin
                    for (int c = 0; c < 8; c++) begin
                        if (have_prev) result[prev_row][c] <= acc[c];
                        acc[c] <= '0;
                    end
                    m <= '0;
                    state <= MAC;
                end
                MAC: begin
                    for (int c = 0; c < 8; c++)
                        acc[c] <= acc[c] + mul(a_val, b[logical_k][c]);
                    mac_count <= mac_count + 16'd8;
                    if (m == 2'd3) begin
                        prev_row <= current_row; have_prev <= 1'b1; m <= '0;
                        if (current_row == 3'd7) state <= FINAL;
                        else begin current_row <= current_row + 3'd1; state <= CLR; end
                    end else m <= m + 2'd1;
                end
                FINAL: begin
                    for (int c = 0; c < 8; c++) result[prev_row][c] <= acc[c];
                    state <= COMPLETE;
                end
                COMPLETE: begin busy <= 1'b0; done <= 1'b1; state <= IDLE; end
                default: begin state <= IDLE; busy <= 1'b0; done <= 1'b0; end
            endcase
        end
    end
endmodule
`default_nettype wire
