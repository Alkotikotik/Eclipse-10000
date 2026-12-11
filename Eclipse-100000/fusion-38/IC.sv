module IC (
    //here we are again i cache
    input logic clk,
    input logic rst_n,

    input logic [22:0] PC,
    input logic [4:0]  PACK_ID,
    input logic fetch_vld,

    output logic [31:0]  IC_instr, //MM_instr, IC stands for integrated circuit and i see, so thats a nice pun wait d cache would be DC holy shit
    output logic IC_hit, IC_miss,
    output logic [4:0]   IC_PACK, //miss machinary allat stuff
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
    logic [63:0] RD_data    [0:1];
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
                RD_data[bram] <= IC_data[PC[9:1]];
            end : IC_BRAM
        end : BRAM36
    endgenerate

    //In the CPU i stored tags in BRAM's parity bits, unfortunately though it
    //doesn't fit here bc in CPU i read 36*4 bits, which is 16parity beats,
    //here i read 36*2 which is 8 parity bits, not enough for 13bit tag
    //So my beloved LUTRAM it is.
    (* ram_style = "distributed" *) logic [12:0] tags [0:63][0:1];
    logic [12:0] RD_tag [0:1];
    initial begin //as shrimple as that
        tags = '{default: '0};
    end
    always_ff @(posedge clk) begin : TAG_RD
        RD_tag <= tags[PC[9:4]];
    end : TAG_RD

    logic [22:0] RD_PC;
    logic [4:0]  RD_PACK;
    logic [0:0]  RD_vld;
    always_ff @(posedge clk or negedge rst_n) begin : RD_RST
        if (!rst_n) begin
            RD_vld <= 1'b0;
        end else begin
            RD_vld <= fetch_vld;
        end
    end : RD_RST
    always_ff @(posedge clk) begin : RD_CRRY
        RD_PC   <= PC;
        RD_PACK <= PACK;
    end : RD_CRRY

    //Shortest one bc PC just arrives
    always_comb begin : QUEUER_RD
        RD_alasdjkh = 1'b0;
        if (SEL_miss) begin
            for (int i = 24; i < 32; i++) begin
                if (PC[23:10] == wait_ln[i]) begin
                    wait_ls[PACK] = 1'b1;
                    RD_alasdjkh = 1'b1;
                    //CRRY it
                end
            end
        end
    end : QUEUER_RD

    //=> SEL (Select) <=//
    //Select instr and other stuff
    logic [0:0]  BRAM0_hit, BRAM1_hit, SEL_hit;
    always_comb begin : TAG_CMP
        BRAM0_hit = RD_tag[0] == RD_PC[22:10];
        BRAM1_hit = RD_tag[1] == RD_PC[22:10]; //im missing something fs
        SEL_hit   = BRAM0_hit | BRAM1_hit;
    end : TAG_CMP

    always_ff @(posedge clk or negedge rst_n) begin : SEL_OUT
        if (!rst_n) begin
            IC_hit  <= 1'b0;
            IC_miss <= 1'b0;
        end else begin
            IC_hit  <= RD_vld & SEL_hit;
            IC_miss <= RD_vld & ~SEL_hit;
            SEL_match <= SEL_alasdjkh;
        end
    end : SEL_OUT
    always_ff @(posedge clk) begin : SEL_INSTR
        IC_PACK <= RD_PACK;
        if (BRAM0_hit) begin
            IC_instr <= RD_PC[0] ? RD_data[0][31:0] : RD_data[0][63:32];
        end else if (BRAM1_hit) begin
            IC_instr <= RD_PC[0] ? RD_data[1][31:0] : RD_data[1][63:32];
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
        if (RD_vld & SEL_hit) begin //i think this is right idk what im writing tho
             LRU[RD_PC[9:4]] <= BRAM0_hit; //thats nice
        end
    end : LRU_UPD

    always_ff @(posedge clk) begin : TAG_WD
        if (MM_ARB.rsp_last) begin
            tags[PC[9:4]][LRU[PC[9:4]]] <= PC[22:10];
        end
    end : TAG_WD

    always_comb begin : QUEUER_SEL
        SEL_alasdjkh = 1'b0;
        if (SEL_miss) begin
            for (int i = 12; i < 24; i++) begin
                if (RD_PC[23:10] == wait_ln[i]) begin
                    wait_ls[RD_PACK] = 1'b1;
                    SEL_alasdjkh = 1'b1;
                end
            end
        end
    end : QUEUER_SEL

    //=> MSS (Miss) <=//
    //Miss handler, so i came up with a p cool thing, even though im sure im
    //not the first one. Basically there is a table of current requests and
    //every time someone misses it first checks if someone already missed that
    //exact thing and waiting for memory, and if yes don't req anything.
    //I believe its helpful bc PACKs are probably generally gonna access data
    //that is near each other, though thats just my hypothesis.
    //That must be in ffs bc i compare every miss to every entry
    logic [18:0] wait_ln [0:31]; //wait line, max 32 entries
    logic [4:0]  req_ong; //which req currently writes to the BRAM
    logic [4:0]  wait_ls [0:31]; //for each PACK which req in wait_ln does it wait on
    logic alasdjkh;

    //this might not fit, i might just want to compare it in the SEL, wait
    //actually why not, half there half here
    always_comb begin : QUEUER_MSS
        alasdjkh = 1'b0;
        if (SEL_miss) begin
            for (int i = 0; i < 12; i++) begin
                if (SEL_PC[23:10] == wait_ln[i]) begin
                    wait_ls[SEL_PACK] = i; //now we are talkign
                    alasdjkh = 1'b1;
                end
            end
        end
    end : QUEUER_MSS

    logic new_req;
    always_ff @(posedge clk) begin
        if (~alasdjkh & ~SEL_found & ~SEL_RD_found) begin //anything with more that 2 words makes me feel bad
            new_req <= SEL_miss;
            //CRRY
        end
    end

    //=> REQ (Request) <=//
    //Yeah yeah request
    logic [4:0] req_id;
    always_ff @(posedge clk) begin : REQUESTER
        if (new_req) begin
            //no more than 32 on flight request can be issued, simply bc there is no way
            req_id <= req_id + 5'b1;
            MM_ARB.req <= 1'b1;
            MM_ARB.req_we <= 1'b0; //not writing anything
            MM_ARB.req_line <= MSS_ln;
            MM_ARB.req_id <= req_id;
            MM_ARB.wr_data <= 63'hDEAD_BEEF;
        end
    end : REQUESTER


endmodule
