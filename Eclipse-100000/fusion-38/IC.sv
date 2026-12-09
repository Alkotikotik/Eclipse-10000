module IC (
    //here we are again i cache
    input logic clk,
    input logic rst_n,

    input logic [22:0] PC,
    input logic [4:0]  PACK,
    input logic fetch_vld,

    output logic [31:0]  IC_instr, //MM_instr, IC stands for integrated circuit and i see, so thats a nice pun wait d cache would be DC holy shit
    output logic IC_hit, IC_miss, IC_PACK, //miss machinary allat stuff
    output logic [31:0]  IC_wake, //for waking up PACKs that wait for the instr

    //bundle of wires going into cache arbiter, and after cache arb the will go to the EMI
    //fusion hierarchy is kinda crazy actually, consider intruction from ddr3 going into GUCH
    //DDR3 -> EMI -> MM_ARB -> IC -> SAM -> GUCH
    MEM_PORT.client MM_ARB,
);

    //2 BRAM36s per SAM of IC should be plenty, in SDP with registered read
    //Imma finally use LRU for this, with choice between either of BRAMs
    genvar BRAM36;
    generate
        for (BRAM36 = 0; BRAM36 < 2; BRAM36++) begin : BRAM36
            (* ram_style = "block" *) logic [63:0] IC [0:511];
            always_ff @(posedge clk) begin : IC_BRAM
                if (refill_we & (refill_BRAM == BRAM36)) begin
                    IC[refill_addr] <= ARB.rsp_data;
                end
                IC_rd   [BRAM36] <= IC[{PC[9:4], PC[3:1]}];
                IC_rdata[BRAM36] <= IC_rd[BRAM36];
            end
        end
    endgenerate

    //In the CPU i stored tags in BRAM's parity bits, unfortunately though it
    //doesn't fit here bc in CPU i read 36*4 bits, which is 16parity beats,
    //here i read 36*2 which is 8 parity bits, not enough for 13bit tag
    //So my beloved LUTRAM it is.
    (* ram_style = "distributed" *) logic [4:0] tags [0:63];


endmodule
