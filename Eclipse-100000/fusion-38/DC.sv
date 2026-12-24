module DC (
    //DC - Data Cache
    //Data cache for fusion-38 its probably gonna be very similar to the IC
    //Or not idk, haven't wrriten it yet
    input logic clk,
    input logic rst_n,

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

    output logic [31:0] DC_out [0:15];
    output logic DC_miss;

    DC_PORT.client UC
);
    //=> RD (Read Data) <=//
    //Yup, shameless copy paste
    logic [63:0] RD_data [0:1];
    logic [2:0]  refill_we, refill_BRAM;
    logic [12:0] refill_addr;
    logic [63:0] refill_data;
    logic [8:0]  raddr;
    assign raddr = {cyc_line[7:0], hit1}; //this is just too good

    genvar bram;
    generate
        for (bram = 0; bram < 16; bram++) begin : BRAM36
            //if you are wondering why are those 64bit words, bc EMI sends refills in
            //in 64bits, actually with IC it ain't a problem.
            //Alright i ran some numbers, we ball 512bit beat(!s) now, hell yeah
            (* ram_style = "block" *) logic [31:0] DC_data [0:511];
            always_ff @(posedge clk) begin : IC_BRAM
                if (refill_we & (refill_BRAM == 3'(bram))) begin
                    IC_data[refill_addr] <= refill_data;
                end
                RD_data[bram] <= IC_data[raddr]; //lane i needs word i bc of scaga dw
                DC_out <= RD_data; //dly ofc
            end : IC_BRAM
        end : BRAM36
    endgenerate

    //So in my CPU cache i did just a direct addressing, in this case it would
    //have been cyc_line[8:0], and its fine for a cpu bc data is rarely 32KB
    //apart and latency is super important there. However for a gpu it isn't
    //as rare, bc PACKs can easily clash, and we basically dgaf about latency.
    //So address has a strand bit that should prevent the clashes. There are
    //two strands, and thus two tags array, for each strand. Btw this is just
    //a rebranding of my IC's way, i just didn't explain it properly there
    (* ram_style = "distributed" *) logic [17:0] tags0 [0:255];
    (* ram_style = "distributed" *) logic [17:0] tags1 [0:255];
    logic [12:0] RD_tag [0:1];
    initial begin //as shrimple as that
        tags0 = '{default: '0};
        tags1 = '{default: '0};
    end

    //The strand is which bram's hit is it, if neither, its a miss
    logic hit0, hit1;
    always_comb begin : TAGGER
        hit0 = (cyc_line[25:8] == tags0[cyc_line[7:0]]);
        hit1 = (cyc_line[25:8] == tags1[cyc_line[7:0]]);
    end : TAGGER

    always_ff @(posedge clk) begin
        DC_miss <= ~(hit0 | hit1);
    end


endmodule
