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
    logic [63:0] refill_data;
    genvar bram;
    generate
        for (bram = 0; bram < 2; bram++) begin : BRAM36
            (* ram_style = "block" *) logic [63:0] IC_data [0:511];
            always_ff @(posedge clk) begin : IC_BRAM
                if (refill_we & (refill_BRAM == 1'(bram))) begin
                    IC_data[refill_addr] <= refill_data;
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
    logic [1:0]  tag_vld [0:63];
    logic [1:0]  RD_tvld;
    always_ff @(posedge clk) begin : TAG_RD
        RD_tag  <= tags[PC[9:4]];
        RD_tvld <= tag_vld[PC[9:4]];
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
        RD_PACK <= PACK_ID;
    end : RD_CRRY

    logic [18:0] wait_ln [0:31]; //wait line, max 32 entries
    logic [31:0] wait_vld;
    logic [6:0]  RD_peq  [0:31];
    //Shortest one bc PC just arrives
    always_ff @(posedge clk) begin : QUEUER_RD
        for (int i = 0; i < 32; i++) begin
            for (int j = 0; j < 6; j++) begin
                RD_peq[i][j] <= PC[4+3*j +: 3] == wait_ln[i][3*j +: 3];
            end
            RD_peq[i][6] <= PC[22] == wait_ln[i][18];
        end
    end : QUEUER_RD

    //=> SEL (Select) <=//
    //Select instr and other stuff
    logic [0:0]  BRAM0_hit, BRAM1_hit, SEL_hit;
    always_comb begin : TAG_CMP
        BRAM0_hit = RD_tvld[0] & (RD_tag[0] == RD_PC[22:10]);
        BRAM1_hit = RD_tvld[1] & (RD_tag[1] == RD_PC[22:10]); //im missing something fs
        SEL_hit   = BRAM0_hit | BRAM1_hit;
    end : TAG_CMP

    always_ff @(posedge clk or negedge rst_n) begin : SEL_OUT
        if (!rst_n) begin
            IC_hit  <= 1'b0;
            IC_miss <= 1'b0;
        end else begin
            IC_hit  <= RD_vld & SEL_hit;
            IC_miss <= RD_vld & ~SEL_hit;
        end
    end : SEL_OUT

    logic [18:0] SEL_ln;
    always_ff @(posedge clk) begin : SEL_CRRY
        IC_PACK <= RD_PACK;
        SEL_ln  <= RD_PC[22:4];
    end : SEL_CRRY
    always_ff @(posedge clk) begin : SEL_INSTR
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
    //So i came up with an idea to use 2bit saturating counter for LRU
    (* ram_style = "distributed" *)logic [1:0] LRU [0:63];
    logic  [1:0] LRU_CUR;
    assign LRU_CUR = LRU[RD_PC[9:4]];

    logic [4:0]  req_ong; //which req currently writes to the BRAM
    logic [12:0] refill_tag;
    logic [0:0]  refill_last;
    logic [18:0] rsp_ln;
    logic [0:0]  rsp_frst, rsp_bram;
    always_comb begin : REFILL_BRAM
        rsp_ln   = wait_ln[MM_ARB.rsp_id];
        rsp_frst = MM_ARB.rsp_vld & (MM_ARB.rsp_beat == 3'h0);
        if (refill_last & (refill_addr[8:3] == rsp_ln[5:0])) begin
            rsp_bram = ~refill_BRAM;
        end else begin
            rsp_bram = LRU[rsp_ln[5:0]][1];
        end
    end : REFILL_BRAM

    //as simple as that
    always_ff @(posedge clk) begin : REFILL
        refill_addr <= {rsp_ln[5:0], MM_ARB.rsp_beat};
        refill_BRAM <= rsp_frst ? rsp_bram : refill_BRAM;
        refill_data <= MM_ARB.rsp_data;
        refill_tag  <= rsp_ln[18:6];
        req_ong     <= MM_ARB.rsp_id;
    end : REFILL

    always_ff @(posedge clk or negedge rst_n) begin : REFILL_RST
        if (!rst_n) begin
            refill_we   <= 1'b0;
            refill_last <= 1'b0;
        end else begin
            refill_we   <= MM_ARB.rsp_vld;
            refill_last <= MM_ARB.rsp_vld & MM_ARB.rsp_last;
        end
    end : REFILL_RST

    always_ff @(posedge clk) begin : LRU_UPD
        if (refill_last) begin
            LRU[refill_addr[8:3]] <= {2{~refill_BRAM}};
        end else if (RD_vld & SEL_hit) begin
            LRU[RD_PC[9:4]] <= BRAM0_hit ? ((LRU_CUR == 2'b11) ? LRU_CUR : LRU_CUR + 2'b1)
                                         : ((LRU_CUR == 2'b00) ? LRU_CUR : LRU_CUR - 2'b1);
        end
    end : LRU_UPD

    always_ff @(posedge clk) begin : TAG_WD
        if (refill_last) begin
            tags[refill_addr[8:3]][refill_BRAM] <= refill_tag;
        end
    end : TAG_WD

    always_ff @(posedge clk or negedge rst_n) begin : TAG_VALID
        if (!rst_n) begin
            for (int i = 0; i < 64; i++) begin
                tag_vld[i] <= 2'b00;
            end
        end else begin
            if (refill_we & (refill_addr[2:0] == 3'h0)) begin
                tag_vld[refill_addr[8:3]][refill_BRAM] <= 1'b0;
            end
            if (refill_last) begin
                tag_vld[refill_addr[8:3]][refill_BRAM] <= 1'b1;
            end
        end
    end : TAG_VALID

    logic [31:0] SEL_match;
    always_ff @(posedge clk) begin : QUEUER_SEL
        for (int i = 0; i < 32; i++) begin
            SEL_match[i] <= wait_vld[i] & (&RD_peq[i]);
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
    logic [4:0]  wait_ls [0:31]; //for each PACK which req in wait_ln does it wait on
    logic alasdjkh;
    logic [31:0] wait_on;
    logic [31:0] free_hot, wake;
    logic [4:0]  mss_idx;

    //Wake em up on the last bit of respective PACK
    always_comb begin : WAKER
        for (int i = 0; i < 32; i++) begin
            free_hot[i] = refill_last & (req_ong == 5'(i));
            wake[i]     = refill_last & wait_on[i] & (wait_ls[i] == req_ong);
        end
    end : WAKER

    //this might not fit, i might just want to compare it in the SEL, wait
    //actually why not, half there half here, yup split it accross 3 cycles
    //and accross bits
    logic [31:0] mss_match, mss_first;
    always_comb begin : QUEUER_MSS
        mss_match = SEL_match & wait_vld & ~free_hot;
        mss_first = mss_match & (~mss_match + 32'h1);
        alasdjkh  = |mss_match;
        mss_idx   = 5'h0;
        for (int i = 0; i < 32; i++) begin
            if (mss_first[i]) begin
                mss_idx = mss_idx | 5'(i);
            end
        end
    end : QUEUER_MSS

    logic  new_req;
    assign new_req = IC_miss & ~alasdjkh;

    always_ff @(posedge clk or negedge rst_n) begin : MSS_ST
        if (!rst_n) begin
            wait_vld <= 32'h0;
            wait_on  <= 32'h0;
            IC_wake  <= 32'h0;
        end else begin
            IC_wake <= wake;
            for (int i = 0; i < 32; i++) begin
                if (free_hot[i]) begin
                    wait_vld[i] <= 1'b0;
                end
                if (wake[i]) begin
                    wait_on[i] <= 1'b0;
                end
            end
            if (new_req) begin
                wait_vld[IC_PACK] <= 1'b1;
            end
            if (IC_miss) begin
                wait_on [IC_PACK] <= 1'b1;
            end
        end
    end : MSS_ST

    always_ff @(posedge clk) begin : MSS_TBL
        if (IC_miss) begin
            if (alasdjkh) begin
                wait_ls[IC_PACK] <= mss_idx; //now we are talkign
            end else begin
                wait_ls[IC_PACK] <= IC_PACK;
            end
        end
        if (new_req) begin
            wait_ln[IC_PACK] <= SEL_ln;
        end
    end : MSS_TBL

    //=> REQ (Request) <=//
    //Yeah yeah request
    logic  [31:0] req_pend, req_hot;
    logic  [18:0] req_ln;
    logic  [4:0]  req_idx;
    logic  req_take;
    assign req_take = ~MM_ARB.req | MM_ARB.req_awck;
    always_comb begin : REQ_PICK
        req_hot = req_pend & (~req_pend + 32'h1);
        req_idx = 5'h0;
        req_ln  = 19'h0;
        for (int i = 0; i < 32; i++) begin
            if (req_hot[i]) begin
                req_idx = req_idx | 5'(i);
                req_ln  = req_ln  | wait_ln[i];
            end
        end
    end : REQ_PICK

    always_ff @(posedge clk or negedge rst_n) begin : REQUESTER
        if (!rst_n) begin
            req_pend    <= 32'h0;
            MM_ARB.req  <= 1'b0;
        end else begin
            if (req_take) begin
                req_pend   <= req_pend & ~req_hot;
                MM_ARB.req <= |req_pend;
            end
            if (new_req) begin
                req_pend[IC_PACK] <= 1'b1;
            end
        end
    end : REQUESTER

    always_ff @(posedge clk) begin : REQ_DATA
        if (req_take) begin
            //no more than 32 on flight request can be issued, simply bc there is no way
            MM_ARB.req_we   <= 1'b0; //not writing anything
            MM_ARB.req_line <= req_ln;
            MM_ARB.req_id   <= req_idx;
            MM_ARB.wr_data  <= 64'hDeadD_BeeF; //worthy 24ffs
        end
    end : REQ_DATA
endmodule
