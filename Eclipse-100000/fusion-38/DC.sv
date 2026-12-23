module DC (
    //DC - Data Cache
    //Data cache for fusion-38 its probably gonna be very similar to the IC
    //Or not idk, haven't wrriten it yet

    //From COAL
    input logic [25:0] cyc_line,
    input logic [0:0]  COAL_vld,
    input logic [15:0] COAL_lmsk,
    input logic [15:0] COAL_we,
    input logic [31:0] COAL_data   [0:15],
    input logic [3:0]  COAL_addrlo [0:15],
    input logic [0:0]  COAL_last,
    input logic [2:0]  COAL_op,
    input logic [4:0]  COAL_PACK,
    input logic [5:0]  COAL_rd,
    input logic [1:0]  COAL_slot,
);




endmodule
