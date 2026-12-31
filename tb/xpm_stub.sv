// The two Xilinx macros in fpga/u200/rf_ddr_bridge.sv, their ports and nothing inside: for tools/check_dividers.sh, which reads the bridge without Vivado
(* blackbox *) module xpm_fifo_async #(
    parameter CDC_SYNC_STAGES = 1, parameter DOUT_RESET_VALUE = "", parameter ECC_MODE = "", parameter FIFO_MEMORY_TYPE = "", parameter FIFO_READ_LATENCY = 1, parameter FIFO_WRITE_DEPTH = 1, parameter FULL_RESET_VALUE = 1, parameter PROG_EMPTY_THRESH = 1, parameter PROG_FULL_THRESH = 1, parameter RD_DATA_COUNT_WIDTH = 1, parameter READ_DATA_WIDTH = 1, parameter READ_MODE = "", parameter RELATED_CLOCKS = 1, parameter SIM_ASSERT_CHK = 1, parameter USE_ADV_FEATURES = "", parameter WAKEUP_TIME = 1, parameter WRITE_DATA_WIDTH = 1, parameter WR_DATA_COUNT_WIDTH = 1
) (
    output logic almost_empty, output logic almost_full, output logic data_valid, output logic dbiterr, input logic [WRITE_DATA_WIDTH-1:0] din, output logic [READ_DATA_WIDTH-1:0] dout, output logic empty, output logic full, input logic injectdbiterr, input logic injectsbiterr, output logic overflow, output logic prog_empty, output logic prog_full, input logic rd_clk, output logic [RD_DATA_COUNT_WIDTH-1:0] rd_data_count, input logic rd_en, output logic rd_rst_busy, input logic rst, output logic sbiterr, input logic sleep, output logic underflow, output logic wr_ack, input logic wr_clk, output logic [WR_DATA_COUNT_WIDTH-1:0] wr_data_count, input logic wr_en, output logic wr_rst_busy
);
endmodule
(* blackbox *) module xpm_cdc_sync_rst #(
    parameter DEST_SYNC_FF = 4, parameter INIT = 1, parameter INIT_SYNC_FF = 0, parameter SIM_ASSERT_CHK = 0
) (
    input logic src_rst, input logic dest_clk, output logic dest_rst
);
endmodule
