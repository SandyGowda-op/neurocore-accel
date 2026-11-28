//==============================================================================
// Module      : scratchpad_controller
// Project     : Descriptor-Driven RISC-V AI Accelerator
//
// Description :
//   DMA-side controller for the banked scratchpad.
//
//   Responsibilities:
//     - Accept 64-bit DMA write transactions
//     - Decode the destination scratchpad bank
//     - Convert byte address to scratchpad word address
//     - Split one 64-bit DMA beat into two 32-bit writes
//       PAIR_WRITE = 0: two writes on consecutive cycles, one beat per 3 cycles
//       PAIR_WRITE = 1: both words in one cycle (even word -> even half,
//                       odd word -> odd half of the bank, see scratchpad_bank),
//                       one beat accepted every cycle
//     - Generate a ready signal for the Transfer Engine
//
//   Current Phase Limitations:
//     - DMA write path only
//     - No compute arbitration
//     - No simultaneous DMA/compute access handling
//     - No FIFO
//     - No advanced backpressure policy
//==============================================================================

`timescale 1ns/1ps
`default_nettype none

module scratchpad_controller #(

    parameter int DMA_DATA_WIDTH  = 64,
    parameter int SPAD_DATA_WIDTH = 32,
    parameter int SPAD_ADDR_WIDTH = 6,
    parameter bit PAIR_WRITE      = 1'b0

)(

    input logic clk,
    input logic rst,

    //==========================================================
    // Transfer Engine Interface
    //==========================================================

    input  logic                      dma_write_enable,
    input  logic [3:0]                dma_bank,
    input  logic [31:0]               dma_address,
    input  logic [DMA_DATA_WIDTH-1:0] dma_write_data,

    output logic                      dma_ready,

    //==========================================================
    // Scratchpad Interface
    //==========================================================

    output logic [1:0]                spad_bank_sel,
    output logic                      spad_en,
    output logic                      spad_we,
    output logic [SPAD_ADDR_WIDTH-1:0] spad_addr,
    output logic [SPAD_DATA_WIDTH-1:0] spad_wdata,
    output logic                       spad_pair,       // 1: spad_wdata -> addr, spad_wdata_hi -> addr+1
    output logic [SPAD_DATA_WIDTH-1:0] spad_wdata_hi

);

//==============================================================================
// Serial path (PAIR_WRITE = 0): IDLE -> WRITE_LOW -> WRITE_HIGH, one beat / 3 cycles
//==============================================================================
logic                       s_dma_ready;
logic [1:0]                 s_bank_sel;
logic                       s_en, s_we;
logic [SPAD_ADDR_WIDTH-1:0] s_addr;
logic [SPAD_DATA_WIDTH-1:0] s_wdata;


//==============================================================================
// Parameter Checking
//==============================================================================

initial begin

    if (DMA_DATA_WIDTH != 64)
        $fatal("scratchpad_controller: DMA_DATA_WIDTH must currently be 64");

    if (SPAD_DATA_WIDTH != 32)
        $fatal("scratchpad_controller: SPAD_DATA_WIDTH must currently be 32");

    if (DMA_DATA_WIDTH != (2 * SPAD_DATA_WIDTH))
        $fatal("scratchpad_controller: DMA/SPAD width relationship invalid");

end

//==============================================================================
// Internal State
//==============================================================================

typedef enum logic [1:0]
{
    IDLE,

    WRITE_LOW,

    WRITE_HIGH

} controller_state_t;

controller_state_t state;
controller_state_t next_state;

//==============================================================================
// Latched DMA Transaction
//==============================================================================

logic [3:0]                 dma_bank_reg;
logic [31:0]                dma_address_reg;
logic [DMA_DATA_WIDTH-1:0]  dma_write_data_reg;

//==============================================================================
// Address Conversion
//
// DMA address is a BYTE address.
//
// Scratchpad address is a 32-bit WORD address.
//
// Therefore:
//
//     word_address = byte_address / 4
//
// The lower two address bits are byte offsets and are discarded.
//
//==============================================================================

logic [SPAD_ADDR_WIDTH-1:0] base_spad_address;

assign base_spad_address =
    dma_address_reg[SPAD_ADDR_WIDTH+1:2];

//==============================================================================
// State Register
//==============================================================================

always_ff @(posedge clk) begin

    if (rst) begin

        state <= IDLE;

        dma_bank_reg      <= '0;
        dma_address_reg   <= '0;
        dma_write_data_reg <= '0;

    end

    else begin

        state <= next_state;

        //------------------------------------------------------
        // Accept new DMA transaction
        //------------------------------------------------------

        if (state == IDLE &&
            dma_write_enable &&
            s_dma_ready)
        begin

            dma_bank_reg       <= dma_bank;
            dma_address_reg   <= dma_address;
            dma_write_data_reg <= dma_write_data;

        end

    end

end

//==============================================================================
// Next-State Logic
//==============================================================================

always_comb begin

    next_state = state;

    case (state)

        //------------------------------------------------------
        // Waiting for DMA transaction
        //------------------------------------------------------

        IDLE:
        begin

            if (dma_write_enable &&
                s_dma_ready)
            begin

                next_state = WRITE_LOW;

            end

        end

        //------------------------------------------------------
        // Write lower 32 bits
        //------------------------------------------------------

        WRITE_LOW:
        begin

            next_state = WRITE_HIGH;

        end

        //------------------------------------------------------
        // Write upper 32 bits
        //------------------------------------------------------

        WRITE_HIGH:
        begin

            next_state = IDLE;

        end

        //------------------------------------------------------
        // Safety
        //------------------------------------------------------

        default:
        begin

            next_state = IDLE;

        end

    endcase

end

//==============================================================================
// Output Logic
//==============================================================================

always_comb begin

    //----------------------------------------------------------
    // Defaults
    //----------------------------------------------------------

    s_dma_ready = 1'b0;

    s_bank_sel = 2'b00;
    s_en       = 1'b0;
    s_we       = 1'b0;
    s_addr     = '0;
    s_wdata    = '0;

    case (state)

        //------------------------------------------------------
        // Controller can accept a new DMA transaction
        //------------------------------------------------------

        IDLE:
        begin

            s_dma_ready = 1'b1;

        end

        //------------------------------------------------------
        // Write lower 32 bits
        //------------------------------------------------------

        WRITE_LOW:
        begin

            s_en       = 1'b1;
            s_we       = 1'b1;

            s_bank_sel =
                dma_bank_reg[1:0];

            s_addr =
                base_spad_address;

            s_wdata =
                dma_write_data_reg[31:0];

        end

        //------------------------------------------------------
        // Write upper 32 bits
        //------------------------------------------------------

        WRITE_HIGH:
        begin

            s_en       = 1'b1;
            s_we       = 1'b1;

            s_bank_sel =
                dma_bank_reg[1:0];

            s_addr =
                base_spad_address + 1'b1;

            s_wdata =
                dma_write_data_reg[63:32];

        end

        //------------------------------------------------------
        // Safety
        //------------------------------------------------------

        default:
        begin

        end

    endcase

end


//==============================================================================
// Pair path (PAIR_WRITE = 1): a beat accepted on cycle t is written on t+1,
// both 32-bit words at once. Always ready, so the FIFO drains one beat / cycle.
//==============================================================================
logic                       p_valid;
logic [1:0]                 p_bank;
logic [SPAD_ADDR_WIDTH-1:0] p_addr;
logic [DMA_DATA_WIDTH-1:0]  p_data;
always_ff @(posedge clk) begin
    if (rst) begin
        p_valid <= 1'b0; p_bank <= '0; p_addr <= '0; p_data <= '0;
    end else begin
        p_valid <= dma_write_enable;
        if (dma_write_enable) begin
            p_bank <= dma_bank[1:0];
            p_addr <= dma_address[SPAD_ADDR_WIDTH+1:2];
            p_data <= dma_write_data;
        end
    end
end

generate if (PAIR_WRITE) begin : g_pair
    assign dma_ready     = 1'b1;
    assign spad_bank_sel = p_bank;
    assign spad_en       = p_valid;
    assign spad_we       = p_valid;
    assign spad_addr     = p_addr;
    assign spad_wdata    = p_data[SPAD_DATA_WIDTH-1:0];
    assign spad_wdata_hi = p_data[DMA_DATA_WIDTH-1:SPAD_DATA_WIDTH];
    assign spad_pair     = p_valid;
end else begin : g_serial
    assign dma_ready     = s_dma_ready;
    assign spad_bank_sel = s_bank_sel;
    assign spad_en       = s_en;
    assign spad_we       = s_we;
    assign spad_addr     = s_addr;
    assign spad_wdata    = s_wdata;
    assign spad_wdata_hi = '0;
    assign spad_pair     = 1'b0;
end endgenerate

endmodule

`default_nettype wire
