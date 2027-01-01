module DC (
    //DC - Data Cache
    //DC is a 32KB read-only strand-wise data cache
    //DC utilizes 574LUTs, 16BRAM18s and 346ffs and does meet 2.5ns target by
    //implementing 6 pipeline stages on a good day
    //
    //Data cache for fusion-38 its probably gonna be very similar to the IC
    //Or not idk, haven't wrriten it yet
    input logic clk,
    input logic rst_n,

    //From COAL
    input  logic [25:0] cyc_line,
    input  logic [25:0] SCAGA0_line,
    input  logic [0:0]  coal_scaga1_isDC,
    input  logic [1:0]  SCAGA1_beat,
    input  logic beat_more,

    output logic [31:0] DC_out [0:15],
    output logic DC_miss,
    output logic DC_awck, dc_scaga1_awck,
    output logic [4:0] DC_ms,
    output logic [0:0] SCAGA1_rply, dc_scaga1_rply,
    output logic [4:0] SCAGA1_slot,
    output logic [4:0] RPLY_slot,

    //So on a new kernel launch MM sends a signal to the DC to clear up its
    //tags so they don't overlap or anything. Actually it should be done on
    //any kernel launch, not just a new one, yes it sucks, but well what can
    //we do
    input logic DC_clr,

    DC_PORT.client UC
);
    //=>> SCAGA1 (Scatter and Gather 1)
    //Okay so you might ask what the fuck.
    //Basically when data moves from SCAGA0 to SCAGA1 we can already read the
    //tags which was worst path prev. So yeah doing some dance for path again,
    //but well what can you do. And yeah this doesn't add any latency, but
    //this is DC only, its like complicated idk how to name it or where to put
    //it so just let it be here.
    logic  [25:0] tag_line;
    assign tag_line = RPLY_vld ? RPLY_line : SCAGA1_hold ? cyc_line : SCAGA0_line;

    //So in my CPU cache i did just a direct addressing, in this case it would
    //have been cyc_line[8:0], and its fine for a cpu bc data is rarely 32KB
    //apart and latency is super important there. However for a gpu it isn't
    //as rare, bc PACKs can easily clash, and we basically dgaf about latency.
    //So address has a strand bit that should prevent the clashes. There are
    //two strands, and thus two tags array, for each strand. Btw this is just
    //a rebranding of my IC's way, i just didn't explain it properly there
    //Tag vld is topbit which yeah bro just super cool
    logic [18:0] tag0_rd [0:3];
    logic [18:0] tag1_rd [0:3];

    //Why not just do regular lutram array? Well thats what i had before,
    //however cleansing was taking 256cycles, which is a little bit too much.
    //And by splitting it into 4 separate banks I can clear up 4x2 strands in
    //one cycle instead of 1x2. Hence cleansing is now 64 cycles, which is
    //a nice change. And what i like about 64 is that its the exact amount of
    //cycles KURVINIT takes, so neither is a bottleneck
    genvar bank;
    generate
        for (bank = 0; bank < 4; bank++) begin : TAG_BANK
            (* ram_style = "distributed" *) logic [18:0] tags0 [0:63];
            (* ram_style = "distributed" *) logic [18:0] tags1 [0:63];
            initial begin //as shrimple as that
                tags0 = '{default: '0};
                tags1 = '{default: '0};
            end
            assign tag0_rd[bank] = tags0[tag_line[5:0]];
            assign tag1_rd[bank] = tags1[tag_line[5:0]];

            //its better to keep them in a separate always_ffs
            always_ff @(posedge clk) begin : TAG_WD0
                if (clr_we | (refill_we & ~refill_addr[0] & (refill_addr[8:7] == 2'(bank)))) begin //and writing vld straight here, perfect
                    tags0[tag_set] <= {~clr_we, refill_tag};
                end
            end : TAG_WD0

            always_ff @(posedge clk) begin : TAG_WD1
                if (clr_we | (refill_we & refill_addr[0] & (refill_addr[8:7] == 2'(bank)))) begin
                    tags1[tag_set] <= {~clr_we, refill_tag};
                end
            end : TAG_WD1
        end : TAG_BANK
    endgenerate

    logic [0:0] SCAGA1_hold, scaga1_ok;
    assign dc_scaga1_rply = beat_more ? SCAGA1_rply : RPLY_vld;
    assign scaga1_ok      = ~RPLY_vld & ~clr_vld & ~DC_clr & (free_cnt > 6'd2);
    always_ff @(posedge clk or negedge rst_n) begin : SCAGA1_RST
        if (!rst_n) begin
            SCAGA1_rply <= 1'b0;
            SCAGA1_hold <= 1'b0;
            DC_awck     <= 1'b0;
        end else begin
            SCAGA1_rply <= dc_scaga1_rply;
            SCAGA1_hold <= coal_scaga1_isDC & ~dc_scaga1_awck;
            DC_awck     <= dc_scaga1_awck;
        end
    end : SCAGA1_RST

    logic [25:0] SCAGA1_line;
    logic [18:0] SCAGA1_tag0, SCAGA1_tag1;
    always_ff @(posedge clk) begin : SCAGA1_CRRY
        SCAGA1_line <= tag_line;
        SCAGA1_tag0 <= tag0_rd[tag_line[7:6]];
        SCAGA1_tag1 <= tag1_rd[tag_line[7:6]];
        if (~beat_more) begin
            SCAGA1_slot <= RPLY_slot;
        end
    end : SCAGA1_CRRY

    //=> RD (Read Data) <=//
    //Yup, shameless copy paste
    logic  [31:0] RD_data [0:15];
    logic  [0:0]  refill_we;
    logic  [8:0]  refill_addr;
    logic  [8:0]  raddr;
    assign raddr = {SCAGA1_line[7:0], hit1}; //this is just too good

    genvar bram;
    generate
        for (bram = 0; bram < 16; bram++) begin : BRAM36
            //if you are wondering why are those 64bit words, bc EMI sends refills in
            //in 64bits, actually with IC it ain't a problem.
            //Alright i ran some numbers, we ball 512bit beat(!s) now, hell yeah
            (* ram_style = "block" *) logic [31:0] DC_data [0:511];
            always_ff @(posedge clk) begin : IC_BRAM
                if (data_we) begin
                    DC_data[data_addr] <= UC.bigass_rsp[bram];
                end
                if (~|SCAGA1_beat) begin
                    RD_data[bram] <= DC_data[raddr]; //lane i needs word i bc of scaga dw
                end
                DC_out [bram] <= RD_data[bram]; //dly ofc
            end : IC_BRAM
        end : BRAM36
    endgenerate

    logic [12:0] RD_tag [0:1];
    //The strand is which bram's hit is it, if neither, its a miss
    logic hit0, hit1;
    always_comb begin : TAGGER
        hit0 = ({1'b1, SCAGA1_line[25:8]} == SCAGA1_tag0);
        hit1 = ({1'b1, SCAGA1_line[25:8]} == SCAGA1_tag1);
    end : TAGGER

    //misses can only happen on the first beat of x4 load, otherwise it would
    //just send redunant misses on the next 3
    logic tvld;
    always_ff @(posedge clk) begin
        DC_miss <= ~(hit0 | hit1) & (DC_awck | SCAGA1_rply) & ~|SCAGA1_beat;
    end

    logic [25:0] RD_cyc_line;
    logic [0:0]  RD_rply;
    logic [4:0]  RD_slot;
    always_ff @(posedge clk) begin : RD_CRRY
        RD_cyc_line <= SCAGA1_line;
        RD_rply     <= SCAGA1_rply & ~|SCAGA1_beat;
        RD_slot     <= SCAGA1_slot;
    end : RD_CRRY

    //DC is all ones
    assign dc_scaga1_awck = coal_scaga1_isDC & ~dc_scaga1_rply & (beat_more | scaga1_ok);

    //For merging, top 5bits are req_id rest are cyc_line[25:6]
    //Addresssed by cyc_line[5:0], it yields about 9 in 19million wrong merges,
    //and does about 0.7% additional reqs from my testing, so it should be fine.
    //And it saves like ~300 LUTs if i were to use regular CAM (Content
    //addressed memory), like i did in the IC.
    //Obv read and check happens in RD, and with a big of fwd its as fast as
    //it needs to be.
    (* ram_style = "distributed" *) logic [24:0] MRG_TBL [0:63];
    initial begin //not sure why am i doing that, but whatever
        MRG_TBL = '{default: '0};
    end

    logic  [24:0] mrg_rd;
    assign mrg_rd = MRG_TBL[SCAGA1_line[5:0]];

    logic [4:0]  RD_mrg_slot;
    logic [0:0]  RD_merge, RD_fwd;
    always_ff @(posedge clk) begin : RD_MRG
        RD_mrg_slot <= mrg_rd[24:20];
        RD_merge    <= (mrg_rd[19:0] == SCAGA1_line[25:6]) & wait_vld[mrg_rd[24:20]];
        RD_fwd      <= (SCAGA1_line == RD_cyc_line) & DC_miss & (~merge | wait_vld[mrg_slot]);
    end : RD_MRG

    //=> RSP (Response) <=//
    //Refill the DC on the miss
    //[30:26] - id, [25:0] cyc_line;
    (* ram_style = "distributed" *) logic [30:0] req_q [0:31];
    logic  [4:0] reqq_t, reqq_h; //how did i not think of reqq before
    logic  reqq_emp, reqq_take;
    assign reqq_emp  = (reqq_t == reqq_h);
    assign reqq_take = (~UC.req | UC.req_awck) & ~reqq_emp;

    (* ram_style = "distributed" *) logic [30:0] wait_ln [0:31];
    (* ram_style = "distributed" *) logic [4:0]  MRG_TOP [0:31];
    logic  [31:0] wait_vld;

    logic  [4:0] mrg_slot;
    logic  [0:0] merge;
    assign mrg_slot = RD_fwd ? RSP_head : RD_mrg_slot;
    assign merge    = RD_fwd | RD_merge;

    always_ff @(posedge clk) begin : REQQ_PUSH
        if (DC_miss & ~merge) begin
            req_q[reqq_h] <= {DC_ms, RD_cyc_line};
            reqq_h <= reqq_h + 1'b1;

            MRG_TBL[RD_cyc_line[5:0]] <= {DC_ms, RD_cyc_line[25:6]};
        end
    end : REQQ_PUSH

    always_ff @(posedge clk) begin : MRG_LINK
        if (DC_miss) begin
            wait_ln[DC_ms] <= {MRG_TOP[mrg_slot], RD_cyc_line};
            MRG_TOP[merge ? mrg_slot : DC_ms] <= DC_ms;
        end
    end : MRG_LINK

    //I had a simple 5 bit counter before, but i realized that since request
    //come all at different times and latencies it can stall badly, like it
    //can wrap back to the 0th after intiating 31st req, however 0th haven't
    //finished yet, so it doesn't init new reqs. However, entries above
    //0 might be free, so it would just stall for no reason. And this q should
    //solve it, it holds free slot ids rather the reqs themselfs, which is neat ofc
    (* ram_style = "distributed" *) logic [4:0] free_q [0:31];
    initial begin
        for (int i = 0; i < 32; i++) begin
            free_q[i] = 5'(i);
        end
    end

    logic  [5:0] free_h, free_t, free_cnt;
    logic  [4:0] cur_id;
    logic  [0:0] free_push;
    always_comb begin : FREE_QUER
        cur_id    = free_q[free_t[4:0]];
        free_cnt  = free_h - free_t;
        free_push = RD_rply & ~DC_miss;
    end : FREE_QUER

    always_ff @(posedge clk) begin : FREE_WR
        if (free_push) begin
            free_q[free_h[4:0]] <= RD_slot;
        end
    end : FREE_WR

    logic [0:0] RSP_vld;
    logic [0:0] data_we, free_all;
    always_ff @(posedge clk or negedge rst_n) begin : RSPER
        if (!rst_n) begin
            free_h    <= 6'd32;
            free_t    <= 6'h0;
            wait_vld  <= 32'h0;
            RSP_vld   <= 1'b0;
            refill_we <= 1'b0;
            data_we   <= 1'b0;
            free_all  <= 1'b0;
        end else begin
            UC.req <= 1'b0;
            if (reqq_take) begin
                UC.req <= 1'b1;
                {UC.req_id, UC.req_line} <= req_q[reqq_t]; //beaut

                reqq_t <= reqq_t + 5'h1;
            end
            if (DC_miss) begin
                wait_vld[DC_ms] <= ~merge;

            end
            if (DC_miss & ~RD_rply) begin
                free_t <= free_t + 6'h1;
            end
            if (free_push) begin
                free_h <= free_h + 6'h1;
            end
            if (UC.rsp_vld) begin
                wait_vld[UC.rsp_id] <= 1'b0;
                //UC will be the first in priority chain here
            end
            RSP_vld   <= UC.rsp_vld;
            refill_we <= RSP_vld;
            data_we   <= refill_we;
            free_all  <= (free_h == {~free_t[5], free_t[4:0]});
        end
    end : RSPER

    logic [25:0] RSP_ln;
    logic [4:0]  RSP_head;
    logic [4:0]  RSP_id;
    always_ff @(posedge clk) begin : RSP_CRRY
        RSP_ln   <= wait_ln[UC.rsp_id][25:0];
        RSP_head <= merge ? mrg_slot : DC_ms;
        RSP_id   <= UC.rsp_id;
    end : RSP_CRRY

    //on double miss use existing RD_slot, otherwise just current id
    assign DC_ms = RD_rply ? RD_slot : cur_id;

    //=> FLIP (Flip the Strand) <=//
    //So i intially wanted to do wain_ln as a q, however q assumes that
    //requests come back in order, which is not always the case bc UC can
    //miss. So the solution is to just flip strand on every refill for every
    //tag, simple as that.
    (* ram_style = "distributed" *) logic flip [0:255];
    initial begin
        flip = '{default: '0};
    end

    always_ff @(posedge clk) begin : FLIPPER
        if (RSP_vld) begin //flipper indeed
            flip[RSP_ln[7:0]] <= ~flip[RSP_ln[7:0]];
        end
    end : FLIPPER

    logic [17:0] refill_tag;
    logic [8:0]  data_addr;
    always_ff @(posedge clk) begin : FLIP_CRRY
        refill_addr <= {RSP_ln[7:0], flip[RSP_ln[7:0]]};
        refill_tag  <= RSP_ln[25:8];
        data_addr   <= refill_addr;
    end : FLIP_CRRY

    //The cleansing takes up 256 cycles, which is a lot, but it writes both
    //tags to zero in one cycle and there aren't much more write ports, so
    //each nothing we can do. Also kernel launch is kinda slow anyways bc of
    //KURV init and stuff. There actually is something we can do i raelized,
    //so i did it, 4banks above
    logic  [0:0] clr_vld;
    logic  [5:0] clr_set;
    logic  [0:0] clr_we;
    assign clr_we = clr_vld & free_all;

    always_ff @(posedge clk or negedge rst_n) begin : CLEANSER
        if (!rst_n) begin
            clr_vld <= 1'b0;
            clr_set <= 6'h0;
        end else if (DC_clr) begin
            clr_vld <= 1'b1;
            clr_set <= 6'h0;
        end else if (clr_we) begin
            clr_vld <= ~&clr_set;
            clr_set <= clr_set + 6'h1;
        end
    end : CLEANSER

    logic  [5:0] tag_set;
    assign tag_set = clr_we ? clr_set : refill_addr[6:1];

    //=> ARR (Arrived line) <=//
    //yet another q, third of fourth one in DC alone i think
    //Anyways this one carries ids of any req
    //So line arrives basically on a UC.rsp_vld and when it does someone has
    //to check who was waiting for this line. And ARR walks through the list
    //of ids who were waiting and "wakes them up" so this is similar to IC's
    //waking up proccess.
    (* ram_style = "distributed" *) logic [4:0] arr_q [0:31];
    logic  [4:0] arr_h, arr_t, arr_nxt;
    logic  arr_emp;
    assign arr_emp = (arr_t == arr_h);
    assign arr_nxt = arr_q[arr_t];

    always_ff @(posedge clk) begin : ARR_WR
        if (RSP_vld) begin
            arr_q[arr_h] <= RSP_id;
        end
    end : ARR_WR

    always_ff @(posedge clk or negedge rst_n) begin : ARR_PTR
        if (!rst_n) begin
            arr_h <= 5'h0;
            arr_t <= 5'h0;
        end else begin
            if (RSP_vld) begin
                arr_h <= arr_h + 5'h1;
            end
            if (arr_take) begin
                arr_t <= arr_t + 5'h1;
            end
        end
    end : ARR_PTR

    logic  [0:0]  ARR_vld;
    logic  [4:0]  ARR_slot, ARR_id;
    logic  [30:0] arr_ln;
    logic  arr_last, arr_take;
    assign arr_ln   = wait_ln[ARR_slot];
    assign arr_last = (ARR_slot == ARR_id);
    assign arr_take = ~beat_more & ~arr_emp & (~ARR_vld | arr_last);

    always_ff @(posedge clk or negedge rst_n) begin : ARR_RST
        if (!rst_n) begin
            ARR_vld <= 1'b0;
        end else begin
            ARR_vld <= arr_take | (ARR_vld & (~arr_last | beat_more));
        end
    end : ARR_RST

    //It takes it from either merged table or wait_ln
    always_ff @(posedge clk) begin : ARR_WALK
        if (~beat_more) begin
            ARR_slot <= arr_take ? MRG_TOP[arr_nxt] : arr_ln[30:26];
        end
        if (arr_take) begin
            ARR_id <= arr_nxt;
        end
    end : ARR_WALK

    //=> RPLY (Replay) <=//
    //So on a miss i just resend missed request back to the DC
    //So it just runs again, but this time it hits bc dc has been refilled
    //Also im capping max allowed reqs at 32 using free_q. And 32 is not the
    //natural cap whatsoever, worst case is 16 lanes * 32 PACKs * 2 slots = 1024 reqs
    //Which im obviosely not building for because it will never happen. And im happy with 32
    logic [0:0] RPLY_vld;
    always_ff @(posedge clk or negedge rst_n) begin : RPLY_RST
        if (!rst_n) begin
            RPLY_vld <= 1'b0;
        end else if (~beat_more) begin
            RPLY_vld <= ARR_vld;
        end
    end : RPLY_RST

    logic [25:0] RPLY_line;
    always_ff @(posedge clk) begin : RPLY_CRRY
        if (~beat_more) begin
            RPLY_slot <= ARR_slot;
            RPLY_line <= arr_ln[25:0];
        end
    end : RPLY_CRRY
endmodule
