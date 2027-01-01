module IC (
    //IC - Instruction Cache
    //IC is a strand-wise read-only LRU 8KB BRAM instruction cache
    //IC utilizes 1039 LUTs, 4 BRAM18s and 1588ffs, and misses 2.5target by
    //-0.126 atm by implementing 2 pipeline stages on a good day.
    //
    //But if SAM would get past it, it should be an easy fix.
    //here we are again i cache
    input logic clk,
    input logic rst_n,

    input logic [22:0] PC,
    input logic [4:0]  PACK_PC,
    input logic fetch_vld,

    //CODE_data is base address of kernel SAM is gonna run, and addresses of
    //cf istructions are unsiged relative to it. Bc i don't have encoding
    //space for more than 32MB of instructions (its 8m instructions btw so
    //plenty)
    input logic [0:0]  CODE_new,
    input logic [25:0] CODE_data,

    output logic [31:0]  IC_instr, //MM_instr, IC stands for integrated circuit and i see, so thats a nice pun wait d cache would be DC holy shit
    output logic IC_hit,
    output logic [4:0]   PACK_IC, //miss machinary allat stuff
    output logic [31:0]  IC_wake, //for waking up PACKs that wait for the instr

    //bundle of wires going into cache arbiter, and after cache arb the will go to the EMI
    //fusion hierarchy is kinda crazy actually, consider intruction from ddr3 going into GUCH
    //Well gotta add COAL here too i suppose, memory is even more complex than i thought here,
    //And its prolly gonna expand too, maybe?
    //DDR3 -> EMI -> MM_ARB -> IC -> SAM -> GUCH
    IC_PORT.client UC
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
    //So my beloved LUTRAM it is. So my beloved bram failed just a little bit
    //It couldn't store tags as 2d array, so i just split it into 2 which
    //saved 500LUTs
    (* ram_style = "distributed" *) logic [12:0] tags0 [0:63];
    (* ram_style = "distributed" *) logic [12:0] tags1 [0:63];
    logic [12:0] RD_tag [0:1];
    initial begin //as shrimple as that
        tags0 = '{default: '0};
        tags1 = '{default: '0};
    end
    logic [1:0]  tag_vld [0:63];
    logic [1:0]  RD_tvld;
    always_ff @(posedge clk) begin : TAG_RD
        RD_tag[0] <= tags0[PC[9:4]];
        RD_tag[1] <= tags1[PC[9:4]];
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
        RD_PACK <= PACK_PC;
    end : RD_CRRY

    //Shortest one bc PC just arrives
    logic [18:0] wait_ln [0:31]; //wait line, max 32 entries
    logic [31:0] wait_vld;
    logic [6:0]  RD_peq  [0:31];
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
        BRAM1_hit = RD_tvld[1] & (RD_tag[1] == RD_PC[22:10]);
        SEL_hit   = BRAM0_hit | BRAM1_hit;
    end : TAG_CMP

    logic [0:0] IC_miss;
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
    logic [0:0]  SEL_way0;
    always_ff @(posedge clk) begin : SEL_CRRY
        PACK_IC <= RD_PACK;
        SEL_ln  <= RD_PC[22:4];
        SEL_way0 <= BRAM0_hit;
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
    assign LRU_CUR = LRU[SEL_ln[5:0]];

    //Basically reading one entry of wait_ln is 32:1 mux which is expensive,
    //but reading one entry of LUTRAM is very cheap, so i copy wait_ln to this
    //data and read it by index.
    (* ram_style = "distributed" *) logic [18:0] wait_lncpy [0:31];

    logic [4:0]  req_ong; //which req currently writes to the BRAM
    logic [12:0] refill_tag;
    logic [0:0]  refill_last;
    logic [31:0] refill_free;
    logic [18:0] rsp_ln;
    logic [0:0]  rsp_frst, rsp_bram;
    always_comb begin : REFILL_BRAM
        rsp_ln   = wait_lncpy[UC.rsp_id];
        rsp_frst = UC.rsp_vld & (UC.rsp_beat == 3'h0);
        if (refill_last & (refill_addr[8:3] == rsp_ln[5:0])) begin
            rsp_bram = ~refill_BRAM;
        end else begin
            rsp_bram = LRU[rsp_ln[5:0]][1];
        end
    end : REFILL_BRAM

    //as simple as that
    always_ff @(posedge clk) begin : REFILL
        refill_addr <= {rsp_ln[5:0], UC.rsp_beat};
        refill_BRAM <= rsp_frst ? rsp_bram : refill_BRAM;
        refill_data <= UC.rsp_data;
        refill_tag  <= rsp_ln[18:6];
        req_ong     <= UC.rsp_id;
    end : REFILL

    always_ff @(posedge clk or negedge rst_n) begin : REFILL_RST
        if (!rst_n) begin
            refill_we   <= 1'b0;
            refill_last <= 1'b0;
            refill_free <= 32'h0;
        end else begin
            refill_we   <= UC.rsp_vld;
            refill_last <= UC.rsp_vld & UC.rsp_last;
            for (int i = 0; i < 32; i++) begin
                refill_free[i] <= UC.rsp_vld & UC.rsp_last & (UC.rsp_id == 5'(i));
            end
        end
    end : REFILL_RST

    always_ff @(posedge clk) begin : LRU_UPD
        if (refill_last) begin
            LRU[refill_addr[8:3]] <= {2{~refill_BRAM}};
        end else if (IC_hit) begin
            LRU[SEL_ln[5:0]] <= SEL_way0 ? ((LRU_CUR == 2'b11) ? LRU_CUR : LRU_CUR + 2'b1)
                                         : ((LRU_CUR == 2'b00) ? LRU_CUR : LRU_CUR - 2'b1);
        end
    end : LRU_UPD

    always_ff @(posedge clk) begin : TAG_WD0
        if (refill_last & ~refill_BRAM) begin
            tags0[refill_addr[8:3]] <= refill_tag;
        end
    end : TAG_WD0

    always_ff @(posedge clk) begin : TAG_WD1
        if (refill_last & refill_BRAM) begin
            tags1[refill_addr[8:3]] <= refill_tag;
        end
    end : TAG_WD1

    always_ff @(posedge clk or negedge rst_n) begin : TAG_VALID //otherwise redef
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
            if (CODE_new) begin
                for (int i = 0; i < 64; i++) begin
                    tag_vld[i] <= 2'b00;
                end
            end
        end
    end : TAG_VALID

    logic [0:0]  MSS_vld1, MSS_vld2, MSS_new1;
    logic [4:0]  MSS_ent1, MSS_ent2, MSS_pack1;
    logic [31:0] SEL_match;
    always_ff @(posedge clk) begin : QUEUER_SEL
        for (int i = 0; i < 32; i++) begin
            SEL_match[i] <= wait_vld[i] & ~refill_free[i] & ~(UC.rsp_vld & UC.rsp_last & (UC.rsp_id == 5'(i))) & (&RD_peq[i])
                          & ~(MSS_new1 & (MSS_ent1 == 5'(i)));
        end
    end : QUEUER_SEL

    //Match check happens in 3 cycles so if in first cycle some PACK missed
    //and issue req to some like and in the next exact cycle some other PACK
    //missed and issued req to the same line they both initiate a req and
    //queuer is too late to handle it. So i just delay last two lines and cmp them.
    logic [6:0]  RD_eq1, RD_eq2;
    logic [0:0]  SEL_fwd1, SEL_fwd2;
    always_ff @(posedge clk) begin : FWDER
        for (int j = 0; j < 6; j++) begin
            RD_eq1[j] <= PC[4+3*j +: 3] == RD_PC [4+3*j +: 3]; //cmp is split across RD and SEL, for path ofc
            RD_eq2[j] <= PC[4+3*j +: 3] == SEL_ln[0+3*j +: 3]; //so it isn't fully in SEL, but whatever
        end
        RD_eq1[6] <= PC[22] == RD_PC[22];
        RD_eq2[6] <= PC[22] == SEL_ln[18];

        SEL_fwd1 <= &RD_eq1;
        SEL_fwd2 <= &RD_eq2;
    end : FWDER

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
            free_hot[i] = refill_free[i];
            wake[i]     = refill_last & wait_on[i] & ((MSS_vld1 & (MSS_pack1 == 5'(i))) ? (MSS_ent1   == req_ong)
                                                                                    : (wait_ls[i] == req_ong));
        end
    end : WAKER

    //this might not fit, i might just want to compare it in the SEL, wait
    //actually why not, half there half here, yup split it accross 3 cycles
    //and accross bits
    logic [0:0]  fwd1, fwd2;
    logic [4:0]  cam_idx;
    always_comb begin : QUEUER_MSS
        fwd1     = SEL_fwd1 & MSS_vld1 & ~(refill_last & (req_ong == MSS_ent1));
        fwd2     = SEL_fwd2 & MSS_vld2 & ~(refill_last & (req_ong == MSS_ent2));
        alasdjkh = |SEL_match | fwd1 | fwd2;
        cam_idx  = 5'h0;
        for (int i = 0; i < 32; i++) begin
            if (SEL_match[i]) begin
                cam_idx = cam_idx | 5'(i);
            end
        end
        mss_idx  = fwd1 ? MSS_ent1 :
                   fwd2 ? MSS_ent2 : cam_idx;
    end : QUEUER_MSS

    logic  new_req;
    assign new_req = IC_miss & ~alasdjkh;

    always_ff @(posedge clk) begin : FWD_SOMETHING
        MSS_vld1  <= IC_miss;
        MSS_new1  <= new_req;
        MSS_ent1  <= alasdjkh ? mss_idx : PACK_IC;
        MSS_pack1 <= PACK_IC;
        MSS_vld2  <= MSS_vld1 & ~(refill_last & (req_ong == MSS_ent1));
        MSS_ent2  <= MSS_ent1;
    end : FWD_SOMETHING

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
                wait_vld[PACK_IC] <= 1'b1;
            end
            if (IC_miss) begin
                wait_on [PACK_IC] <= 1'b1;
            end
        end
    end : MSS_ST

    always_ff @(posedge clk) begin : MSS_TBL
        if (MSS_vld1) begin
            wait_ls[MSS_pack1] <= MSS_ent1; //now we are talkign
        end
        if (IC_miss) begin //changing to it from new_req adds 40MHz, bc of huge fanout
            wait_ln[PACK_IC] <= SEL_ln;
        end
    end : MSS_TBL

    always_ff @(posedge clk) begin : WAIT_LNQ_WR
        if (IC_miss) begin //And it doesn't matter bc 1)same PACK can't miss two times in a row, 2) on merge wait_vld stays 0 so its ignored
            wait_lncpy[PACK_IC] <= SEL_ln;
        end
    end : WAIT_LNQ_WR

    //=> REQ (Request) <=//
    //Yeah yeah request
    //I replaced my prev version with this new req_queue(q is queue)
    //version, which is req FIFO, i think i initially planned it but i forgot
    //to do it so now i did it.
    (* ram_style = "distributed" *) logic [23:0] req_q [0:31];
    logic  [5:0]  req_wr, req_rd;
    logic  req_take, req_emp;
    assign req_take = ~UC.req | UC.req_awck;
    assign req_emp  = req_wr == req_rd;

    always_ff @(posedge clk) begin : REQ_PUSH
        if (new_req) begin
            req_q[req_wr[4:0]] <= {PACK_IC, SEL_ln};
        end
    end : REQ_PUSH

    always_ff @(posedge clk or negedge rst_n) begin : REQUESTER
        if (!rst_n) begin
            req_wr     <= 6'h0;
            req_rd     <= 6'h0;
            UC.req     <= 1'b0;
        end else begin
            if (new_req) begin
                req_wr <= req_wr + 6'h1;
            end
            if (req_take) begin
                UC.req <= ~req_emp;
                if (~req_emp) begin
                    req_rd <= req_rd + 6'h1;
                end
            end
        end
    end : REQUESTER

    logic [25:0] CODE_base;
    always_ff @(posedge clk or negedge rst_n) begin : CODE_CODE
        if (!rst_n) begin
            CODE_base <= 26'h0;
        end else if (CODE_new) begin
            CODE_base <= CODE_data;
        end
    end : CODE_CODE

    always_ff @(posedge clk) begin : REQ_DATA
        if (req_take) begin
            //no more than 32 on flight request can be issued, simply bc there is no way
            UC.req_line <= CODE_base + {7'h0, req_q[req_rd[4:0]][18:0]};
            UC.req_id   <= req_q[req_rd[4:0]][23:19];
        end
    end : REQ_DATA
endmodule
