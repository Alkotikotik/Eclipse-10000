module IC (
    //here we are again i cache
    input logic clk,
    input logic rst_n,

    input logic [22:0] PC,
    input logic [4:0]  PACK,
    input logic fetch_vld,

    output logic [31:0]  IC_instr, //MM_instr, IC stands for integrated circuit and i see, so thats a nice pun wait d cache would be DC holy shit
    output logic IC_hit, IC_miss,
    output logic [4:0] IC_PACK, //miss machinary allat stuff
    output logic [31:0]  IC_wake, //for waking up PACKs that wait for the instr

    //bundle of wires going into cache arbiter, and after cache arb the will go to the EMI
    //fusion hierarchy is kinda crazy actually, consider intruction from ddr3 going into GUCH
    //DDR3 -> EMI -> MM_ARB -> IC -> SAM -> GUCH
    MEM_PORT.client MM_ARB
);

    //=> RD (Read Data) <=//
    //Initiate the read
    //2 BRAM36s per SAM of IC should be plenty, in SDP with registered read
    //Imma finally use LRU for this, with choice between either of BRAMs
    logic [63:0] IC_rd    [0:1];
    logic [0:0]  refill_we, refill_BRAM;
    logic [8:0]  refill_addr;
    genvar bram;
    generate
        for (bram = 0; bram < 2; bram++) begin : BRAM36
            (* ram_style = "block" *) logic [63:0] IC_data [0:511];
            always_ff @(posedge clk) begin : IC_BRAM
                if (refill_we & (refill_BRAM == 1'(bram))) begin
                    IC_data[refill_addr] <= MM_ARB.rsp_data;
                end
                IC_rd[bram] <= IC_data[PC[9:1]];
            end : IC_BRAM
        end : BRAM36
    endgenerate

    //In the CPU i stored tags in BRAM's parity bits, unfortunately though it
    //doesn't fit here bc in CPU i read 36*4 bits, which is 16parity beats,
    //here i read 36*2 which is 8 parity bits, not enough for 13bit tag
    //So my beloved LUTRAM it is.
    (* ram_style = "distributed" *) logic [12:0] tags [0:63][0:1];
    logic [12:0] cur_tag [0:1];
    initial begin //as shrimple as that
        tags = '{default: '0};
    end
    always_ff @(posedge clk) begin : TAG_RD
        cur_tag <= tags[PC[9:4]];
    end : TAG_RD

    logic [22:0] SEL_pc;
    logic [4:0]  SEL_pack;
    logic [0:0]  SEL_vld;
    always_ff @(posedge clk or negedge rst_n) begin : RD_VLD
        if (!rst_n) begin
            SEL_vld <= 1'b0;
        end else begin
            SEL_vld <= fetch_vld;
        end
    end : RD_VLD
    always_ff @(posedge clk) begin : RD_DLY
        SEL_pc   <= PC;
        SEL_pack <= PACK;
    end : RD_DLY

    //=> SEL (Select) <=//
    //Select instr and other stuff
    logic [0:0]  BRAM0_hit, BRAM1_hit, SEL_hit;
    always_comb begin : TAG_CMP
        BRAM0_hit = cur_tag[0] == SEL_pc[22:10];
        BRAM1_hit = cur_tag[1] == SEL_pc[22:10]; //im missing something fs
        SEL_hit   = BRAM0_hit | BRAM1_hit;
    end : TAG_CMP

    always_ff @(posedge clk or negedge rst_n) begin : SEL_OUT
        if (!rst_n) begin
            IC_hit  <= 1'b0;
            IC_miss <= 1'b0;
        end else begin
            IC_hit  <= SEL_vld & SEL_hit;
            IC_miss <= SEL_vld & ~SEL_hit;
        end
    end : SEL_OUT
    always_ff @(posedge clk) begin : SEL_INSTR
        IC_PACK <= SEL_pack;
        if (BRAM0_hit) begin
            IC_instr <= SEL_pc[0] ? IC_rd[0][31:0] : IC_rd[0][63:32];
        end else if (BRAM1_hit) begin
            IC_instr <= SEL_pc[0] ? IC_rd[1][31:0] : IC_rd[1][63:32];
        end
    end : SEL_INSTR

    //I've wanted to do LRU for a while, its a fun story actually, at some
    //point i heard LRU cache somewhere, and for a long time i thought that it
    //was a legit cache strat, but when i started doing my CPU cache
    //i realized that in its purest form its not viable whatsoever, too much
    //logic, later it turned out that it isn't even used for hardware caches...
    //But here i am using it, its simple 2 way one though, 1 bit per BRAM to
    //indicate which entry was the oldest or youngest i suppose
    (* ram_style = "distributed" *) logic LRU [0:63];
    always_ff @(posedge clk) begin : LRU_UPD
        if (SEL_vld & SEL_hit) begin //i think this is right idk what im writing tho
             LRU[SEL_pc[9:4]] <= BRAM0_hit; //thats nice
        end
    end : LRU_UPD

    always_ff @(posedge clk) begin : TAG_WD
        if (MM_ARB.rsp_last) begin
            tags[PC[9:4]][LRU[PC[9:4]]] <= PC[22:10];
        end
    end : TAG_WD
endmodule
