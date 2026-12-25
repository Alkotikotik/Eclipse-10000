module DC (
    //DC - Data Cache
    //Data cache for fusion-38 its probably gonna be very similar to the IC
    //Or not idk, haven't wrriten it yet
    input logic clk,
    input logic rst_n,

    //From COAL
    input  logic [25:0] cyc_line,
    input  logic [0:0]  COAL_vld,
    input  logic [2:0]  COAL_op,

    output logic [31:0] DC_out [0:15],
    output logic DC_miss,
    output logic DC_awck,

    DC_PORT.client UC
);
    //=> RD (Read Data) <=//
    //Yup, shameless copy paste
    logic  [31:0] RD_data [0:15];
    logic  [0:0]  refill_we;
    logic  [8:0]  refill_addr;
    logic  [8:0]  raddr;
    assign raddr = RPLY_vld ? wait_ln[RPLY_slot] : {cyc_line[7:0], hit1}; //this is just too good

    genvar bram;
    generate
        for (bram = 0; bram < 16; bram++) begin : BRAM36
            //if you are wondering why are those 64bit words, bc EMI sends refills in
            //in 64bits, actually with IC it ain't a problem.
            //Alright i ran some numbers, we ball 512bit beat(!s) now, hell yeah
            (* ram_style = "block" *) logic [31:0] DC_data [0:511];
            always_ff @(posedge clk) begin : IC_BRAM
                if (refill_we) begin
                    DC_data[refill_addr] <= UC.bigass_rsp[bram];
                end
                RD_data[bram] <= DC_data[raddr]; //lane i needs word i bc of scaga dw
                DC_out [bram] <= RD_data[bram]; //dly ofc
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
    //Tag vld is topbit which yeah bro just super cool
    (* ram_style = "distributed" *) logic [18:0] tags0 [0:255];
    (* ram_style = "distributed" *) logic [18:0] tags1 [0:255];
    logic [12:0] RD_tag [0:1];
    initial begin //as shrimple as that
        tags0 = '{default: '0};
        tags1 = '{default: '0};
    end

    //The strand is which bram's hit is it, if neither, its a miss
    logic hit0, hit1;
    always_comb begin : TAGGER
        hit0 = ({1'b1, cyc_line[25:8]} == tags0[cyc_line[7:0]]);
        hit1 = ({1'b1, cyc_line[25:8]} == tags1[cyc_line[7:0]]);
    end : TAGGER

    logic tvld;
    always_ff @(posedge clk) begin
        DC_miss <= ~(hit0 | hit1) & DC_awck;
    end

    logic [25:0] RD_cyc_line;
    logic [0:0]  RD_rply;
    logic [4:0]  RD_slot;
    always_ff @(posedge clk) begin : RD_CRRY
        RD_cyc_line <= cyc_line;
        RD_rply     <= RPLY_vld;
        RD_slot     <= RPLY_slot;
    end : RD_CRRY

    //DC is all ones
    assign DC_awck = COAL_vld & &COAL_op & ~wait_full;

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
    assign mrg_rd = MRG_TBL[cyc_line[5:0]];

    logic [4:0]  RD_mrg_slot;
    logic [0:0]  RD_merge, RD_fwd;
    always_ff @(posedge clk) begin : RD_MRG
        RD_mrg_slot <= mrg_rd[24:20];
        RD_merge    <= (mrg_rd[19:0] == cyc_line[25:6]) & wait_vld[mrg_rd[24:20]];
        RD_fwd      <= (cyc_line == RD_cyc_line) & DC_miss & (~merge | wait_vld[mrg_slot]);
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
    logic  [0:0]  wait_full;

    logic  [4:0] mrg_slot;
    logic  [0:0] merge;
    assign mrg_slot = RD_fwd ? RSP_head : RD_mrg_slot;
    assign merge    = RD_fwd | RD_merge;

    always_ff @(posedge clk) begin : REQQ_PUSH
        if (DC_miss & ~merge) begin
            req_q[reqq_h] <= {cur_id, RD_cyc_line};
            reqq_h <= reqq_h + 1'b1;

            MRG_TBL[RD_cyc_line[5:0]] <= {cur_id, RD_cyc_line[25:6]};
        end
    end : REQQ_PUSH

    always_ff @(posedge clk) begin : MRG_LINK
        if (DC_miss) begin
            wait_ln[cur_id] <= {MRG_TOP[mrg_slot], RD_cyc_line};
            MRG_TOP[merge ? mrg_slot : cur_id] <= cur_id;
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
    always_comb begin : FREE_QER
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
    always_ff @(posedge clk or negedge rst_n) begin : RSPER
        if (!rst_n) begin
            free_h    <= 6'd32;
            free_t    <= 6'h0;
            wait_vld  <= 32'h0;
            wait_full <= 1'b0;
            RSP_vld   <= 1'b0;
            refill_we <= 1'b0;
        end else begin
            UC.req <= 1'b0;
            RPLY_vld <= 1'b0;
            if (reqq_take) begin
                UC.req <= 1'b1;
                {UC.req_id, UC.req_line} <= req_q[reqq_t]; //beaut

                reqq_t <= reqq_t + 5'h1;
            end
            if (DC_miss) begin
                wait_vld[cur_id] <= ~merge;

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
                if (wait_vld[UC.rsp_id]) begin
                    RPLY_vld <= 1'b1;
                    RPLY_slot <= wait_ln[UC.rsp_id]; //that does seem right
                end
            end
            wait_full <= (free_cnt <= 6'd2);
            RSP_vld   <= UC.rsp_vld;
            refill_we <= RSP_vld;
        end
    end : RSPER

    logic [25:0] RSP_ln;
    logic [4:0]  RSP_head;
    logic [4:0]  RSP_id;
    always_ff @(posedge clk) begin : RSP_CRRY
        RSP_ln   <= wait_ln[UC.rsp_id][25:0];
        RSP_head <= merge ? mrg_slot : cur_id;
        RSP_id   <= UC.rsp_id;
    end : RSP_CRRY

    //yet another q, third of fourth one in DC alone i think
    //Anyways this one carries ids of any req
    (* ram_style = "distributed" *) logic [4:0] land_q [0:31];
    logic  [4:0] land_h, land_t, land_nxt;
    logic  land_emp;
    assign land_emp = (land_t == land_h);
    assign land_nxt = land_q[land_t];

    always_ff @(posedge clk) begin : LAND_WR
        if (RSP_vld) begin
            land_q[land_h] <= RSP_id;
        end
    end : LAND_WR

    always_ff @(posedge clk or negedge rst_n) begin : LAND_PTR
        if (!rst_n) begin
            land_h <= 5'h0;
            land_t <= 5'h0;
        end else begin
            if (RSP_vld) begin
                land_h <= land_h + 5'h1;
            end
            if (land_take) begin
                land_t <= land_t + 5'h1;
            end
        end
    end : LAND_PTR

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
    always_ff @(posedge clk) begin : FLIP_CRRY
        refill_addr <= {RSP_ln[7:0], flip[RSP_ln[7:0]]};
        refill_tag  <= RSP_ln[25:8];
    end : FLIP_CRRY

    //its better to keep them in a separate always_ffs
    always_ff @(posedge clk) begin : TAG_WD0
        if (refill_we & ~refill_addr[0]) begin //and writing vld straight here, perfect
            tags0[refill_addr[8:1]] <= {1'b1, refill_tag};
        end
    end : TAG_WD0

    always_ff @(posedge clk) begin : TAG_WD1
        if (refill_we & refill_addr[0]) begin
            tags1[refill_addr[8:1]] <= {1'b1, refill_tag};
        end
    end : TAG_WD1

    //=> RPLY (Replay) <=//
    //So on a miss i just resend missed request back to the DC
    //So it just runs again, but this time it hits bc dc has been refilled
    //Also im capping max allowed reqs at 32 using free_q. And 32 is not the
    //natural cap whatsoever, worst case is 16 lanes * 32 PACKs * 2 slots = 1024 reqs
    //Which im obviosely not building for because it will never happen. And im happy with 32

    logic [0:0] RPLY_vld;
    logic [4:0] RPLY_slot;
    logic [0:0] land_take;


endmodule
