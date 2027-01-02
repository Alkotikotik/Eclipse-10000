module SAM (
    //SAM - Scheduler and Arbiter Monolith
    input logic clk,
    input logic rst_n, //rst is back, idk how to feel about it

    //23bits for 32MB of SDRAM
    output logic [22:0] PC,
    output logic [4:0]  PACK_PC,
    output logic fetch_vld,
    input  logic [4:0]  PACK_IC,
    input  logic [31:0] IC_wake,
    //fixed 32bit instructions, i think its nice
    input  logic [31:0] IC_instr,
    input  logic IC_hit,

    //MM passes data to the SAM at kernel launch of KURV and its conf, then
    //writes to TBL. And XMU_T just reads KURV_CONF
    input logic [0:0]  KURV_new,
    input logic [71:0] KURV_data [0:1],
    input logic [23:0] KURV_CONF,

    //MM does the same thing for uniforms, 8 total btw, 4 for each int and efp
    input logic [0:0]  UNIF_new,
    input logic [4:0]  UNIF_addr,
    input logic [31:0] UNIF_data,

    //So when MM runs a kernel it continiosely launches PACKs, it means that
    //it sends initial PC for PACK and launch number, then PACK picks that
    //data up and executes the kernel using launch number. And kernel is just
    //a set of instructions that SAM is gonna run on a lot of data.
    input logic new_lch,
    input logic [22:0] PC_lch,
    input logic [31:0] ln, //launch number, nice pun
    input logic [15:0] lch_msk,

    //COAL interface
    output logic [31:0] ras [0:15],
    output logic [12:0] imm13,
    output logic [15:0] mem_msk,
    output logic [2:0]  mem_op,
    output logic [33:0] mem_data [0:15],

    output logic [4:0]  mem_PACK,
    output logic [5:0]  mem_rd,
    output logic [1:0]  mem_slot,
    output logic [0:0]  new_mem,
    output logic [1:0]  mem_size,

    input  logic Q_Q_full,
    input  logic bad_stack, bad_heap,

    input  logic [0:0]  GA_vld,
    input  logic [15:0] GA_lmsk,
    input  logic [33:0] GA_data [0:15],
    input  logic [0:0]  GA_last,
    input  logic [5:0]  GA_row,
    input  logic [4:0]  GA_PACK,
    input  logic [5:0]  GA_rd,
    input  logic [1:0]  GA_slot,

    input  logic [4:0]  DLY2_PACK,
    input  logic [1:0]  DLY2_slot,

    //back to MM
    output logic lch_awck,
    output logic SAM_chillin
);
    //Before we start i want to clarify that i just switched to 16 lanes from
    //12, hell yeah i never liked 12anyways, and im super happy about it.
    //Nontheless there are some leftovers of 12 lanes somewhere probably so if
    //you see them just know that
    //Also one more thing, SAM is huge, and its a huge miss im sorry for that,
    //but well it is what it is. Main thing is that it works great, and is
    //optimized.

    //=> PREISS / FILL (Pre-Issue / Fill) <=//
    //Obviosely full issuer didn't fit into ISS, as expected.
    //So new PREISS stage, here i find the winner and issue only next cycle.
    //Also most of non-issue ISS code is here now.
    //Also the FILL is here, it is a little confusing, but essentially i've
    //got two separate pipelines runnning in here, put instrs into PACKs and
    //issue PACKs, they are independant of each other.

    //first things first check whether sam is idle, one signal should be fine
    //for MM, might want to extend it later, or not
    logic [31:0] PACKs_busy;
    always_comb begin : BUSY_CMP
        for (int p = 0; p < 32; p++) begin
            PACKs_busy[p] = PACKs_sts[p] != FREE;
        end
    end : BUSY_CMP

    always_ff @(posedge clk or negedge rst_n) begin : CHILLIN_CHECK
        if (!rst_n) begin
            SAM_chillin <= 1'b0;
        end else begin
            SAM_chillin <= ~|PACKs_busy & ~LCH_vld & ~new_lch;
        end
    end : CHILLIN_CHECK

    //Each GUCH(or XMUs) gets its own set of regs, 48 32bit regs to be precise.
    //They stored accross 3 banks of 16 registers
    //RF - register file
    (* keep = "true" *) logic [8:0] RF_raddr [0:1][0:2];
    logic [8:0]  RF_waddr [0:2];
    logic [0:0]  RF_we    [0:2]; //holy moly its legal
    logic [15:0] RF_wmsk;
    logic [33:0] RF_wdata  [0:15][0:2];
    logic [33:0] PACK_regs [0:15][0:2];
    logic [33:0] PACK_rdata[0:15][0:2];
    genvar lane, bank;
    generate
        for (lane = 0; lane < 16; lane++) begin : LANE
            for (bank = 0; bank < 3; bank++) begin : BANK
                (* ram_style = "block" *) logic [33:0] RF [0:511];
                always_ff @(posedge clk) begin : W_R //world record
                    if (RF_we[bank] & RF_wmsk[lane]) begin
                        RF[RF_waddr[bank]]  <= RF_wdata[lane][bank];
                    end
                    PACK_regs [lane][bank]  <= RF[RF_raddr[lane / 8][bank]]; //thats for registered read btw
                    PACK_rdata[lane][bank]  <= PACK_regs[lane][bank];
                end : W_R
            end : BANK
        end : LANE
    endgenerate

    typedef enum logic [1:0] {
        FREE, //no kernel on the PACK, aka its free
        HUNGRY, //There is kernel, and it needs next instr
        WAITING, //PACK stores decoded instruction, but not neccessary ready, it can still be blocked by deps or XMU-T gating stuff
        RSVNG
    } PACK_sts;

    //So in SIMT PACKs can issue instruction even if previos issue of that exact PACK hasn't finished. The only issue is the hazard of using register that hasn't been written yet but should have been. Write-use or
    //whatever its called. I solve it by having a buffer of two rd registers
    //that are in the pipeline and if PACK wants to issue an instruction it
    //has to make sure they don't collide. 5 bits to address a PACK btw
    //My encoding is (85 total bits): (much more now)
    //Yup i moved bunch of stuff to LUTRAM, it saves like 900LUTs, i love
    //lutram actually.
    (* ram_style = "distributed" *) logic [31:0] PACKs_instrs  [0:31];
    (* ram_style = "distributed" *) logic [15:0] PACKs_msks    [0:31];     //valid/invalid mask for each GUCH for divergence
    (* ram_style = "distributed" *) logic [5:0]  PACKs_waitra  [0:31]; //registers for waiting PACKs
    (* ram_style = "distributed" *) logic [5:0]  PACKs_waitrb  [0:31];
    (* ram_style = "distributed" *) logic [5:0]  PACKs_waitrc  [0:31];
    (* ram_style = "distributed" *) logic [1:0]  PACKs_conf    [0:31];
    (* ram_style = "distributed" *) logic [31:0] PACKs_lns     [0:31]; //launch numbers
    (* ram_style = "distributed" *) logic [22:0] PACKs_ret     [0:255]; //8return addresses per PACK
    PACK_sts     PACKs_sts     [0:31];    //states: free / needs fetch / instr buffered
    logic [22:0] PACKs_PCs     [0:31];
    logic [5:0]  cnt_rd [0:15]; //6bit cnt per lane, only if cnt is 0; lane is active
    logic [3:0]  PACKs_used    [0:31];   //Whether rd register is valid or nah
    logic [3:0][6:0] rds_rd;            //4 rds i've been talking about, yes i switched to 4 rds i mean to 4 dep slots
    logic [3:0]  PACKs_blk     [0:31]; //That gives better results on load heavy kernels and prett cheap, wait i think i told it already somewhere
    logic [5:0]  PACKs_waitrd  [0:31]; //registers of PACK thats pending
    logic [15:0] PACKs_trus    [0:31];
    (* ram_style = "distributed" *) logic [31:0] PACKs_cmpoison [0:31];
    logic [1:0]  PACKs_cnfq    [0:31];
    logic [31:0] PACKs_isXMUT, PACKs_isATAN, PACKs_isCF, PACKs_isMEM;
    logic [31:0] PACKs_hun, PACKs_hunhi;

    logic [31:0] needs_slot;
    logic [1:0]  ISS_hold;
    logic [0:0]  ISS_free;
    logic [31:0] ISS_hot;
    logic [0:0]  cf_res, cf_end;
    logic [22:0] cf_pc;
    logic [31:0] JMP_pcw, JMP_stw;
    logic [0:0]  JMP_end;
    logic [22:0] JMP_pc;
    logic [15:0] cnt_sel, cnt_on, cnt_aft;

    //just a big mux on operands, every flag i could possibly need(for now)
    logic [5:0] instr_rd,  instr_ra, instr_rb, instr_rc;
    logic [0:0] FMA_instr, IFMA_instr, XMU_instr, MEM_instr, GUCH_instr, cnt_instr;

    //ALU here is misc GUCH ops, like i2f, add/sub shift etc
    logic  [5:0] alu_op;
    assign alu_op = IC_instr[10:5];

    logic  ALU_cmp, ALU_rb, ALU_rc;
    assign ALU_cmp =  alu_op[5] & ~alu_op[3];
    assign ALU_rb  = (alu_op[5:3] == 3'b000) | (alu_op[5:2] == 4'b0010) | (alu_op[5:3] == 3'b100);

    logic  cmp_op, cnt_tru, ter_tru;
    assign cmp_op  = (IC_instr[31:29] == 3'b100) & ((IC_instr[4:2] == 3'b000) | ((IC_instr[4:2] == 3'b100) & ALU_cmp));
    assign cnt_tru = (IC_instr[31:28] == 4'b1011) & (IC_instr[27:26] == 2'b01);
    assign ter_tru = (IC_instr[31:29] == 3'b111)  & IC_instr[4] & ~|IC_instr[3:1];
    assign ALU_rc  = ((alu_op[5:3] == 3'b001) & |alu_op[1:0]) | (alu_op[5:3] == 3'b010);

    //So it was pretty bad just now, but I realized that my ISA kinda sucked,
    //so I re-encoded everything, now every register is in the same field. But
    //sometimes some else can be in place of those registers, as suggested by
    //those signals below. Turns out it drastically improves the decoding,
    //from 91LUTs to 24LUTs of muxes, but it might be a little bit more
    //confusing, but i would consider it as a real "tradeoff" or something.
    logic rd_used, ra_used, rb_used, rc_used, rd_is_rc, rd_is_ra, rc_is_ra, rc_is_rd;
    always_comb begin : REG_MUX
        rd_used    = 1'b0;
        ra_used    = 1'b0;
        rb_used    = 1'b0;
        rc_used    = 1'b0;
        rd_is_rc   = 1'b0;
        rd_is_ra   = 1'b0;
        rc_is_ra   = 1'b0;
        rc_is_rd   = 1'b0;
        FMA_instr  = 1'b0;
        IFMA_instr = 1'b0;
        XMU_instr  = 1'b0;
        MEM_instr  = 1'b0;
        GUCH_instr = 1'b0;
        cnt_instr  = 1'b0;
        unique case (IC_instr[31:29])
            3'b000: begin //FMA
                {rd_used, ra_used, rb_used, rc_used} = 4'b1111;
                FMA_instr = 1'b1;
            end
            3'b001: begin //IFMA
                {rd_is_rc, ra_used, rb_used, rc_used} = 4'b1111;
                IFMA_instr = 1'b1;
            end
            3'b010: begin //XMU
                rd_used   = 1'b1;
                rc_is_ra  = IC_instr[4:1] == 4'b1001;
                ra_used   = ~rc_is_ra;
                rb_used   = (IC_instr[4:1] == 4'b1000) | (IC_instr[4:1] == 4'b1001) | (IC_instr[4:1] == 4'b1111) | (IC_instr[4:1] == 4'b1101);
                rc_used   = IC_instr[4:1] == 4'b1111;
                XMU_instr = 1'b1;
            end
            3'b100: begin //GUCH
                GUCH_instr = 1'b1;
                unique case (IC_instr[4:2])
                    //i love sv for that, and overall too
                    3'b000:         {ra_used, rb_used, rc_used} = 3'b111;
                    3'b001, 3'b011: {rd_used, ra_used, rb_used, rc_used} = 4'b1111;
                    3'b010:         {rd_used, ra_used, rb_used} = 3'b111;
                    3'b100: begin
                        ra_used  = ~ALU_rc;
                        rc_is_ra = ALU_rc;
                        rd_used  = ~ALU_cmp;
                        rb_used  = ALU_rb;
                    end
                    default: ;
                endcase
            end
            3'b101: begin
                if (IC_instr[28]) begin
                    cnt_instr = 1'b1;
                end
            end
            3'b011: begin //Memory
                ra_used   = 1'b1;
                MEM_instr = 1'b1;
                if (IC_instr[2]) begin
                    rd_used  = 1'b1;
                end else begin
                    rc_is_rd = 1'b1;
                    rd_is_ra = IC_instr[3];
                end
            end
            3'b110: begin //LI
                rd_used = 1'b1;
                ra_used = 1'b1;
            end
            3'b111: begin
                if (IC_instr[4]) begin
                    {rd_used, rb_used, rc_used} = 3'b111;
                    ra_used = |IC_instr[3:1];
                end
            end
            default: ;
        endcase
    end : REG_MUX

    //6'd63 means discard. And yeah thats pretty clean if you ask me
    //6'd61 is 1/255 least useful imo, and its to indicate that cmp_tru should
    //be written. In rarest cases it can clash, but shouldn't happen too often
    assign instr_rd = rd_is_rc ? IC_instr[10:5]  : rd_is_ra ? IC_instr[22:17] : rd_used ? IC_instr[28:23] : cmp_op ? 6'd61 : 6'd63;
    assign instr_ra = ra_used  ? IC_instr[22:17] : (cnt_tru | ter_tru) ? 6'd61 : 6'd63;//? IC_instr[22:17] : 6'd63;
    assign instr_rb = rb_used  ? IC_instr[16:11] : 6'd63;
    assign instr_rc = rc_is_ra ? IC_instr[22:17] : rc_is_rd ? IC_instr[28:23] : rc_used ? IC_instr[10:5] : 6'd63;

    logic [4:0]  PACK_lch;
    logic [31:0] LCH_hot, LCH_free;
    logic [0:0]  LCH_vld;
    logic [22:0] LCH_PC;
    logic [31:0] LCH_ln;
    logic [15:0] LCH_mask;
    always_comb begin : FIND_LCH
        LCH_free = 32'h0; //not found
        if (new_lch) begin
            for (int i = 31; i >= 0; i--) begin //lowest first
                LCH_free[i] = (PACKs_sts[i] == FREE) & ~LCH_hot[i];
            end
        end
    end : FIND_LCH

    assign lch_awck = |LCH_free;
    always_comb begin : LCH_ENC
        PACK_lch = 5'h1F;
        for (int k = 0; k < 32; k++) begin
            PACK_lch = PACK_lch & (LCH_hot[k] ? 5'(k) : 5'h1F);
        end
    end : LCH_ENC always_ff @(posedge clk or negedge rst_n) begin : LCH_DEC
        if (!rst_n) begin
            LCH_hot <= 32'h0;
            LCH_vld <= 1'b0;
        end else begin
            //this is the same thing as i do for winner, and i realized that
            //i haven't explain it. So, instead of 5bit compare each time
            //i want to use it, bc PACK is addressed by 5bits, i compare all
            //32 PACKs at ones using a loop, and since only one bit is true
            //It works. Kinda hard to explain, main purpose is reduce fanout
            //and save luts(this one saves 900 holy shit).
            LCH_hot <= LCH_free & (~LCH_free + 32'h1);
            LCH_vld <= lch_awck;
        end
    end : LCH_DEC

    //Simple round-robin fetching for now, gotta love randomely placed operands in the ISA
    //Also this is kinda expensive, but im afraid there is no way around it.
    //Also again FILL ->(can't use *> here) PREISS are two separate pipeline stages that run
    //after each other, just as regular ones are. However, FILLER can't go into ISS because
    //ISS reads what fill wrote. I could create another stage before PREISS,
    //but that wouldn't add latency actually, because issue
    //path is unchanged and its what matters. And therefore it would add
    //confusion. And whilst this scheme adds confusion too, i believe it is better
    logic  [0:0]  FILL_vld;
    logic  [4:0]  FILL_pack;
    logic  [4:0][5:0] fill_fld;
    logic  [0:0]  fill_multi;
    logic  [4:0]  fill_use, FILL_use;
    logic  [3:0][4:0] FILL_eqhi, FILL_eqlo;
    logic  [5:0]  FILL_rd, FILL_ra, FILL_rb, FILL_rc;
    logic  [22:0] FILL_PC;
    logic  [31:0] FILL_instr;
    logic  [3:0]  blk_comb;
    logic  [0:0]  FILL_isEND;
    //Each instruction has to know whether it depends on any other in-flight instruction of that PACK.
    //tbh thats just ISA decoding, nothing too complicated. It is
    //a replacement of prev version i had which was too slow.
    always_comb begin : DEST_GET
        fill_multi  = MEM_instr & &IC_instr[3:2];
        fill_fld[0] = IC_instr[28:23];
        fill_fld[1] = IC_instr[22:17];
        fill_fld[2] = IC_instr[16:11];
        fill_fld[3] = IC_instr[10:5];
        fill_fld[4] = 6'd61;

        fill_use[0] = rd_used | rc_is_rd;
        fill_use[1] = ra_used | rd_is_ra | rc_is_ra;
        fill_use[2] = rb_used;
        fill_use[3] = rc_used | rd_is_rc;
        fill_use[4] = cmp_op  | cnt_tru  | ter_tru;
    end : DEST_GET
    always_ff @(posedge clk) begin : DEST_CMP
        FILL_isEND <= IC_instr[31:26] == 6'b101011;
        FILL_use   <= fill_use;
        for (int j = 0; j < 4; j++) begin
            for (int i = 0; i < 5; i++) begin
                FILL_eqhi[j][i] <= rds_rd[j][5:2] == fill_fld[i][5:2];
                FILL_eqlo[j][i] <= rds_rd[j][6] | (rds_rd[j][1:0] == fill_fld[i][1:0]) | (fill_multi & (i == 0));
            end
        end
    end : DEST_CMP
    always_comb begin : BLK_CMP
        for (int j = 0; j < 4; j++) begin
            blk_comb[j] = FILL_isEND | |(FILL_eqhi[j] & FILL_eqlo[j] & FILL_use);
        end
    end : BLK_CMP

    logic  [2:0] coll;
    assign coll = {
        (FILL_ra[5:4] == FILL_rb[5:4]) & ~&FILL_ra[5:4],
        (FILL_ra[5:4] == FILL_rc[5:4]) & ~&FILL_ra[5:4],
        (FILL_rb[5:4] == FILL_rc[5:4]) & ~&FILL_rb[5:4]
    };
    logic  [1:0] FILL_conf;
    logic  [0:0] FILL_isXMUT, FILL_isMEM;
    assign FILL_conf   = {&coll, |coll & ~&coll};
    assign FILL_isXMUT = (FILL_instr[31:29] == 3'b010) & (~FILL_instr[4] | (FILL_instr[3] & ~FILL_instr[1]));
    assign FILL_isMEM  = FILL_instr[31:29] == 3'b011;

    //No more round robin now its a proper fetcher that finds next
    //HUNGRY PACK and uses it. 32 1bit compares in parallel, shouldn't be tooo bad
    //Wait i think its my worst path already, well whatever
    //Also its biased towards the bottom, which i think i can fix it by making
    //it cyclic somehow prolly. Up up there we go a cyclic fetcher, it picks
    //only the PACK whos index above preiovesely picked one, if there isn't
    //one it loops backwards. It should fix the starving
    logic [31:0] fill_hunset;
    logic [31:0] sum_msk, sum_hun;
    logic [31:0] picked;
    logic [31:0] avai_hi;
    always_comb begin : FIND_HUNGRY
        for (int i = 0; i < 32; i++) begin
            fill_hunset[i] = (iss_win[i] & ~PACKs_isCF[i]) | LCH_hot[i] | (JMP_stw[i] & ~JMP_end) | IC_wake[i];
        end
        //this adder used as priority picker is peak, it only keeps lowest bit
        //of a number in only carry chains
        sum_msk = ~PACKs_hunhi + 32'h1;
        sum_hun = ~PACKs_hun   + 32'h1;
        picked  = |PACKs_hunhi ? (PACKs_hunhi & sum_msk) : (PACKs_hun & sum_hun);
        avai_hi = |PACKs_hunhi ? (PACKs_hunhi ^ sum_msk) : (PACKs_hun ^ sum_hun);
    end : FIND_HUNGRY

    //Its one for all bits above PACK that has just been picked
    logic [31:0] PICK_hot;
    logic [0:0]  PICK_vld;
    always_ff @(posedge clk or negedge rst_n) begin : PICK_REG
        if (!rst_n) begin
            PACKs_hun   <= 32'h0;
            PACKs_hunhi <= 32'h0;
            PICK_hot    <= 32'h0;
            PICK_vld    <= 1'b0;
        end else begin
            PICK_hot    <= picked;
            PICK_vld    <= |PACKs_hun;
            PACKs_hun   <= (PACKs_hun & ~picked) | fill_hunset;
            PACKs_hunhi <= (PACKs_hun | fill_hunset) & avai_hi;
        end
    end : PICK_REG

    logic [5:0]  PACK_nxt;
    logic [22:0] fill_pcnxt, RD_pcaft, SEL_pcaft;
    always_comb begin : PACK_ENC
        PACK_nxt = {PICK_vld, 5'h0}; //that used to look cool but timing is more important
        fill_pcnxt = 23'h0;
        for (int k = 0; k < 32; k++) begin //thats def going on a critical path
            fill_pcnxt |= {23{PICK_hot[k]}} & PACKs_PCs[k];
            PACK_nxt[4:0] |= {5{PICK_hot[k]}} & 5'(k);
        end
    end : PACK_ENC

    always_ff @(posedge clk or negedge rst_n) begin : FETCHER
        if (!rst_n) begin //long time no see rst...
            fetch_vld <= 1'b0;
            FILL_vld <= 1'b0;
        end else begin
            fetch_vld <= PACK_nxt[5];
            FILL_vld  <= IC_hit; //delayed hit
            FILL_pack <= PACK_IC;
            FILL_rd   <= instr_rd;
            FILL_ra   <= instr_ra;
            FILL_rb   <= instr_rb;
            FILL_rc   <= instr_rc;
            RD_pcaft  <= PC + 23'h1;
            SEL_pcaft <= RD_pcaft;
            FILL_PC   <= SEL_pcaft; //inc by 32 bits, 4byte addressible
            FILL_instr <= IC_instr;
            if (PACK_nxt[5]) begin
                //thats for IC
                PC <= fill_pcnxt;
                PACK_PC <= PACK_nxt[4:0];
            end
        end
    end : FETCHER

    always_ff @(posedge clk) begin : FILLER
        if (FILL_vld) begin
            PACKs_PCs   [FILL_pack] <= FILL_PC;
            PACKs_instrs[FILL_pack] <= FILL_instr;
            //this is for a waiting instruction
            PACKs_waitrd[FILL_pack] <= FILL_rd;
            PACKs_waitra[FILL_pack] <= FILL_ra;
            PACKs_waitrb[FILL_pack] <= FILL_rb;
            PACKs_waitrc[FILL_pack] <= FILL_rc;
            PACKs_conf  [FILL_pack] <= {&coll, |coll & ~&coll};
            PACKs_blk   [FILL_pack] <= blk_comb;
            PACKs_cnfq  [FILL_pack] <= FILL_conf;

            //Only slot 63 discards, ~&[5:4] trick doesn't work bc of uniforms.
            needs_slot  [FILL_pack] <= ~&FILL_rd;
            PACKs_isXMUT[FILL_pack] <= FILL_isXMUT;
            PACKs_isATAN[FILL_pack] <= (FILL_instr[31:29] == 3'b010) & (FILL_instr[4:1] == 4'b0101);
            PACKs_isCF  [FILL_pack] <= FILL_instr[31:29] == 3'b101;
            PACKs_isMEM [FILL_pack] <= FILL_isMEM;
            if (FILL_instr[31:26] == 6'b101001) begin
                PACKs_ret[{FILL_pack, FILL_instr[25:23]}] <= FILL_PC;
            end
        end
        for (int k = 0; k < 32; k++) begin
            if (LCH_hot  [k]) begin
                PACKs_PCs[k] <= LCH_PC;
            end
            if (JMP_pcw  [k]) begin
                PACKs_PCs[k] <= JMP_pc;
            end
        end
    end : FILLER

    //I original had GTO planned, with with 2instruction deep buffer its
    //essentially useless, so plain oldest first is fine. The age matrix is
    //kinda cool, for each PACK store whether every other PACK is older or
    //newer using only 1 bit. Additionally second half is ~[j][i] so it
    //doesn't need full [31:0][31:0];
    //Winner is PACK that will get issued next cycle btw.
    logic [5:0] isscomb;
    logic age_matrix [0:31][0:31];
    logic [31:0] winner; //only one bit can be true
    logic [31:0] ready_mtrx;
    logic any, issued;

    logic  [31:0] PREISS_winner, iss_win;
    logic  [0:0]  PREISS_any, PREISS_odd;
    logic  [0:0]  XMUT_open, xmut_go, XMUT_cvld;
    logic  [31:0] XMUT_rdy, XMUT_cand;
    logic  [19:0] XMUT_rsv;
    logic  [19:0] WB_blkout;
    logic  [31:0] PACKs_blkout;
    logic  [31:0] PACKs_rdy, rdy_nxt, blkout_nxt;
    logic  [3:0]  rdy_used [0:31];
    logic  [1:0]  free_slot [0:31];
    assign iss_win = PREISS_winner & {32{ISS_free}};
    assign issued  = PREISS_any & ISS_free;

    //So my previos picker was a straighforward one, it compared age of every
    //pack to every other (considering symmetry ofc) and used the oldest one.
    //However that is 31 compares which didnt' quite fit, they were 350MHz. So
    //the solution is to split them into two halfs, odd and even, doesn't
    //really matter which halfs so i chose odd and even. Then compare ages
    //independently only within a halfs and on then decide which
    //winner gets picked by PREISS_odd which is just a flip signal. Well not
    //exactly flip bc there is XMU-T too but thats for later. So this fixes the path
    //However as you might assume if all hungry PACKs miraculasly were odd or
    //even they would issue only every other cycle. And from my super
    //scientific approximation that shouldn't happen too often.
    always_comb begin : PICKER
        isscomb = 6'b111111; //not found
        for (int k = 0; k < 32; k++) begin //check is PACK is ready for each PACK
            ready_mtrx[k] = PACKs_rdy[k] & (1'(k) != PREISS_odd);
        end
        for (int i = 0; i < 32; i++) begin
            any = 1'b1; //for each matrix check if its free and whether its oldest for everyone else.
            if (ready_mtrx[i]) begin
                for (int j = 0; j < 32; j++) begin
                    if (PACKs_rdy[j] & (j != i) & (1'(j) == 1'(i))) begin
                        any = any & ((i > j) ? age_matrix[i][j] : ~age_matrix[j][i]);
                    end
                end
            end
            winner[i] = ready_mtrx[i] & any;
        end
        for (int i = 0; i < 32; i++) begin
            isscomb = isscomb & (iss_win[i] ? 6'(i) : 6'h3F);
        end
    end : PICKER

    always_ff @(posedge clk or negedge rst_n) begin : PREISS
        if (!rst_n) begin
            PREISS_winner <= 32'h0;
            PREISS_any    <= 1'b0;
            PREISS_odd    <= 1'b0;
        end else if (~PREISS_any | ISS_free) begin
            PREISS_winner <= xmut_go ? XMUT_cand : winner;
            PREISS_any    <= xmut_go | |ready_mtrx;
            PREISS_odd    <= PREISS_odd ^ ~xmut_go;
        end else begin
            PREISS_winner <= PREISS_winner & ~PACKs_isXMUT & ~PACKs_blkout;
            PREISS_any    <= |(PREISS_winner & ~PACKs_isXMUT & ~PACKs_blkout);
        end
    end : PREISS

    //=> ISS (Issue) <=//
    //Decode and fetch instruction instruction, choose PACK, and then issue.

    //So this is second stage of winner mux, it uses computed results from
    //PREISS and actually assings a winner.
    logic [1:0]  free;
    logic [5:0]  win_a, win_b, win_c, win_rd;
    logic [31:0] win_instr;
    logic [15:0] win_msk;
    logic [1:0]  win_conf;
    logic [0:0]  win_XMUT, win_ATAN;
    logic [4:0]  win_idx;
    always_comb begin : WIN_ENCO
        win_idx = 5'h1F;
        for (int k = 0; k < 32; k++) begin
            win_idx = win_idx & (PREISS_winner[k] ? 5'(k) : 5'h1F);
        end
    end : WIN_ENCO

    always_comb begin : WIN_MUX
        free      = 2'b00;
        win_a     = PACKs_waitra[win_idx];
        win_b     = PACKs_waitrb[win_idx];
        win_c     = PACKs_waitrc[win_idx];
        win_rd    = 6'h0;
        win_instr = PACKs_instrs[win_idx];
        win_msk   = PACKs_msks[win_idx];
        win_conf  = PACKs_conf[win_idx];
        win_XMUT  = 1'b0;
        win_ATAN  = 1'b0;
        for (int k = 0; k < 32; k++) begin //operands for each winner
            free      = free      | (free_slot[k]    & {2{PREISS_winner[k]}});
            win_rd    = win_rd    | (PACKs_waitrd[k] & {6{PREISS_winner[k]}});
            win_XMUT  = win_XMUT  | (PACKs_isXMUT[k] & PREISS_winner[k]);
            win_ATAN  = win_ATAN  | (PACKs_isATAN[k] & PREISS_winner[k]);
        end
    end : WIN_MUX

    logic  XMUT_iss, ATAN_iss;
    assign XMUT_iss = issued & win_XMUT;
    assign ATAN_iss = issued & win_ATAN;
    always_ff @(posedge clk or negedge rst_n) begin : XMUT_RSV
        if (!rst_n) begin
            XMUT_rsv  <= 20'h0;
            XMUT_open <= 1'b0;
        end else begin
            XMUT_rsv  <= {1'b0, XMUT_rsv[19:1]} | ({20{XMUT_iss}} & 20'h0007F) | ({20{ATAN_iss}} & 20'hFFC00);
            XMUT_open <= ~xmut_go & ~XMUT_iss & ~|XMUT_rsv[7:2] & ~C_Q_alarm;
        end
    end : XMUT_RSV

    //So XMUT is getting its own private and luxerious picker, independent of
    //main one. When it picks it waits until XMU-T is free, and as soon as it
    //is it injects that PACK into the main picker. I did it so XMU-T doesn't
    //compete for a main rdy_nxt which was the worst path and instead they
    //have their own XMU-T rdy.
    assign xmut_go = XMUT_open & XMUT_cvld;
    always_ff @(posedge clk or negedge rst_n) begin : XMUT_PICK
        if (!rst_n) begin
            XMUT_cand <= 32'h0;
            XMUT_cvld <= 1'b0;
        end else begin
            XMUT_cand <= XMUT_rdy & (~XMUT_rdy + 32'h1);
            XMUT_cvld <= |XMUT_rdy;
        end
    end : XMUT_PICK

    always_comb begin : SLOT_PICK
        for (int k = 0; k < 32; k++) begin
            free_slot[k] = ~PACKs_used[k][0] ? 2'd0 : ~PACKs_used[k][1] ? 2'd1 : ~PACKs_used[k][2] ? 2'd2 : 2'd3;
        end
    end : SLOT_PICK

    always_ff @(posedge clk) begin : ISSUER
        for (int k = 0; k < 32; k++) begin
            if (iss_win[k]) begin
                if (needs_slot[k]) begin
                    PACKs_used[k][free_slot[k]] <= needs_slot[k]; //nice comeback
                    //if issued its good
                end
            end
            for (int j = 0; j < 4; j++) begin
                if (wb_done[k][j] | XMUT_done[k][j]) begin //clear up after wb
                    PACKs_used[k][j] <= 1'b0;
                end
            end
        end
    end : ISSUER

    always_ff @(posedge clk) begin : MSK_WR
        if (LCH_vld) begin
            PACKs_msks[PACK_lch] <= LCH_mask;
        end
    end : MSK_WR

    always_ff @(posedge clk) begin : LAUNCHER
        LCH_PC  <= PC_lch;
        LCH_ln  <= ln;
        LCH_mask <= lch_msk;
        if (LCH_vld) begin
            PACKs_lns[PACK_lch] <= LCH_ln;
        end
    end : LAUNCHER

    always_ff @(posedge clk or negedge rst_n) begin : AGER
        if (!rst_n) begin
            for (int i = 0; i < 32; i++) begin
                for (int j = 0; j < 32; j++) begin
                    age_matrix[i][j] <= 1'b0;
                end
            end
        end else begin
            for (int i = 1; i < 32; i++) begin
                for (int j = i - 2; j >= 0; j = j - 2) begin
                    if (LCH_hot[i]) begin
                        age_matrix[i][j] <= 1'b0; //set an age matrix as i explaied
                    end else if (LCH_hot[j]) begin
                        age_matrix[i][j] <= 1'b1;
                    end
                end
            end
        end
    end : AGER

    //simple states fsm
    always_ff @(posedge clk or negedge rst_n) begin : PACK_STS
        if (!rst_n) begin
            for (int k = 0; k < 32; k++) begin
                PACKs_sts[k] <= FREE;
            end
        end else begin
            for (int k = 0; k < 32; k++) begin
                if (iss_win[k]) begin
                    PACKs_sts[k] <= PACKs_isCF[k] ? RSVNG : HUNGRY;
                end else if (FILL_vld & (FILL_pack == 5'(k))) begin
                    PACKs_sts[k] <= WAITING;
                end else if (LCH_hot[k]) begin
                    PACKs_sts[k] <= HUNGRY;
                end else if (JMP_stw[k]) begin
                    PACKs_sts[k] <= JMP_end ? FREE : HUNGRY;
                end
            end
        end
    end : PACK_STS

    logic [4:0]  PACK_ISS; //shout out big Nil
    logic [5:0]  ISS_a, ISS_b, ISS_c;
    logic [0:0]  isINIT_valid; //back to peak naming
    logic [1:0]  ISS_slot;
    logic [5:0]  ISS_rd;
    logic [31:0] ISS_instr;
    logic [15:0] ISS_msk;
    always_ff @(posedge clk) begin : ISS_CRRY
        if (issued) begin
            PACK_ISS  <= isscomb[4:0];
            ISS_hot   <= PREISS_winner;
            ISS_a     <= win_a;
            ISS_b     <= win_b;
            ISS_c     <= win_c;

            ISS_slot  <= free;
            ISS_msk   <= win_msk;
            ISS_instr <= win_instr;
            ISS_rd    <= win_rd;
        end
    end : ISS_CRRY

    //So i had 2 dep slots previosely, but i decided to switch to 4 since im
    //doing 4x loads. Tbh i decided to do it even before doing it.
    //Anyways i realized that i can store it in beloved lutram which basically even
    //improved my dep slot thing.
    genvar dslot;
    generate
        for (dslot = 0; dslot < 4; dslot++) begin : RDS_SLOT
            (* ram_style = "distributed" *) logic [6:0] PACKs_rds [0:31];
            always_ff @(posedge clk) begin : RDS_WR
                if ((ISS_slot == 2'(dslot)) & ~&ISS_rd) begin
                    PACKs_rds[PACK_ISS] <= {(ISS_instr[31:29] == 3'b011) & &ISS_instr[3:2], ISS_rd};
                end
            end : RDS_WR
            assign rds_rd[dslot] = PACKs_rds[PACK_IC];
        end : RDS_SLOT
    endgenerate

    logic  ISS_efp;
    assign ISS_efp = (ISS_instr[31:29] == 3'b000)
                   | ((ISS_instr[31:29] == 3'b010) & ISS_instr[0])
                   | ((ISS_instr[31:29] == 3'b111) & ISS_instr[4] & ISS_instr[0])
                   | ((ISS_instr[31:29] == 3'b100) & ((ISS_instr[4:2] == 3'b000) | ((ISS_instr[4:2] == 3'b100) & (ISS_instr[10:7] == 4'b0101))));

    logic [2:0] ISS_a_hot, ISS_b_hot, ISS_c_hot;
    logic [0:0] vanquished_a, vanquished_b, vanquished_c;
    always_ff @(posedge clk or negedge rst_n) begin : VANQ_ST
        if (!rst_n) begin
            ISS_a_hot  <= 3'b000;
            ISS_b_hot  <= 3'b000;
            ISS_c_hot  <= 3'b000;
            ISS_hold   <= 2'd0;
            ISS_free   <= 1'b1;
            isINIT_valid <= 1'b0;
        end else if (issued) begin
            ISS_a_hot  <= {win_a[5:4] == 2'd2, win_a[5:4] == 2'd1, win_a[5:4] == 2'd0};
            ISS_b_hot  <= {win_b[5:4] == 2'd2, win_b[5:4] == 2'd1, win_b[5:4] == 2'd0};
            ISS_c_hot  <= {win_c[5:4] == 2'd2, win_c[5:4] == 2'd1, win_c[5:4] == 2'd0};
            ISS_hold   <= win_conf;
            ISS_free   <= ~|win_conf;
            isINIT_valid <= 1'b1;
        end else begin
            //I might be a little crazy, SAM can't issue on a stall cycle
            ISS_a_hot  <= 3'b000;
            ISS_b_hot  <= ISS_b_hot &  ISS_a_hot;
            ISS_c_hot  <= ISS_c_hot & (ISS_a_hot | ISS_b_hot);
            ISS_hold   <= |ISS_hold ? ISS_hold - 2'b1 : 2'b0;
            ISS_free   <= ~ISS_hold[1];
            isINIT_valid <= isINIT_valid & |ISS_hold;
        end

    end : VANQ_ST

    //Two BRAM36s in True dual port mode give two independent 72bit reads
    //per cycle, therefore allowing 2 XMU-Ts per SAM.
    (* ram_style = "block" *) logic [71:0] TBL [0:1023];
    initial begin
        $readmemh("transcendentals.mem", TBL);
    end
    logic [71:0] TBL_regs [0:1];
    logic [71:0] TBL_data [0:1];
    logic [9:0]  rom_addr [0:1];
    logic [9:0]  TBL_addr [0:1];
    logic [5:0]  wd_addr;

    assign TBL_addr[0] = KURV_new ? {3'b111, wd_addr, 1'b0} : rom_addr[0];
    assign TBL_addr[1] = KURV_new ? {3'b111, wd_addr, 1'b1} : rom_addr[1];

    //Vivado complains and doesn't infer the BRAM so i gotta split them by
    //ports and blah blah
    always_ff @(posedge clk) begin : TBL_PORTA
        if (KURV_new) begin
            TBL[TBL_addr[0]] <= KURV_data[0];
        end
        TBL_regs[0] <= TBL[TBL_addr[0]];
        TBL_data[0] <= TBL_regs[0];
    end : TBL_PORTA
    always_ff @(posedge clk) begin : TBL_PORTB
        if (KURV_new) begin
            TBL[TBL_addr[1]] <= KURV_data[1];
        end
        TBL_regs[1] <= TBL[TBL_addr[1]];
        TBL_data[1] <= TBL_regs[1];
    end : TBL_PORTB
    always_ff @(posedge clk or negedge rst_n) begin : KURV_CNT
        if (!rst_n) begin
            wd_addr <= 6'd0;
        end else if (KURV_new) begin
            wd_addr <= wd_addr + 6'd1;
        end
    end : KURV_CNT

    //=> INIT (Initiate) <=//
    //Initiate the register read
    //So i intially thought i was crazy, but then i realized that im actually
    //onto something, its actually is a good idea. Basically right here all
    //this VANQ shenanigans are for bank conflicts, since two registers can be
    //in the same BRAM18 there is no way to read them both in one cycle. And
    //idea is, flare should never allow it, and its honestly generally simple
    //to guarantee, just spread regs 16apart and you are good, but well im not
    //a pussy lmao. So if i register a register collision i read registers
    //that i can read, and then vanquish them, that hence frees slot for
    //a next one.
    assign vanquished_a = |ISS_a_hot;
    assign vanquished_b = |(ISS_b_hot & ~ISS_a_hot);
    assign vanquished_c = |(ISS_c_hot & ~ISS_a_hot & ~ISS_b_hot);

    always_comb begin : VANQ
        for (int j = 0; j < 2; j++) begin
            for (int i = 0; i < 3; i++) begin
                RF_raddr[j][i] = {PACK_ISS, ISS_a_hot[i] ? ISS_a[3:0] : ISS_b_hot[i] ? ISS_b[3:0] : ISS_c[3:0]};
            end
        end
    end : VANQ

    logic [0:0]  INIT_vanq_a, INIT_vanq_b, INIT_vanq_c;
    logic [5:0]  INIT_a, INIT_b, INIT_c;
    //So GUCH_ID and PACK_ID registers, they indicate which PACK or register
    //is it. GUCH_ID is just loop's i and PACK_ID is isscomb.
    //Alright i decided to ditch PACK_ID in favor of launch number bc launch
    //number is far more useful, in fact its almost impossible to use gpu
    //efficiently without being able to read launch number as far as
    //i understand.
    logic [0:0]  INIT_isGUCH_IDa, INIT_isGUCH_IDb, INIT_isGUCH_IDc;
    logic [0:0]  INIT_islna, INIT_islnb, INIT_islnc;
    logic [31:0] INIT_ln;
    logic [31:0] INIT_imm;
    logic [0:0]  INIT_efp, INIT_fire;
    logic [1:0]  INIT_slot;
    logic [4:0]  INIT_pack;
    logic [5:0]  INIT_rd;
    logic [31:0] INIT_instr;
    logic [15:0] INIT_msk;
    logic [5:0]  INIT_cnt [0:15];
    logic [15:0] INIT_trus;
    logic [15:0][1:0] INIT_cmpoison;
    logic [22:0] INIT_ret;
    logic [31:0] INIT_hot;
    always_ff @(posedge clk) begin : BIG_INIT
        INIT_vanq_a <= vanquished_a;
        INIT_vanq_b <= vanquished_b;
        INIT_vanq_c <= vanquished_c;

        INIT_a <= ISS_a;
        INIT_b <= ISS_b;
        INIT_c <= ISS_c;

        INIT_isGUCH_IDa <= (ISS_a == 6'd61) & ~ISS_efp;
        INIT_isGUCH_IDb <= (ISS_b == 6'd61) & ~ISS_efp;
        INIT_isGUCH_IDc <= (ISS_c == 6'd61) & ~ISS_efp;
        INIT_islna  <= (ISS_a == 6'd62) & ~ISS_efp;
        INIT_islnb  <= (ISS_b == 6'd62) & ~ISS_efp;
        INIT_islnc  <= (ISS_c == 6'd62) & ~ISS_efp;

        INIT_efp   <= ISS_efp;
        INIT_fire  <= isINIT_valid & ~|ISS_hold; //can PACK fire, or is stall of some kind
        INIT_pack  <= PACK_ISS;
        INIT_ln    <= PACKs_lns[PACK_ISS];
        INIT_instr <= ISS_instr;
        INIT_msk   <= ISS_msk;
        INIT_cnt   <= cnt_rd;
        INIT_trus  <= PACKs_trus[PACK_ISS];
        INIT_cmpoison <= PACKs_cmpoison[PACK_ISS];
        INIT_ret   <= PACKs_ret[{PACK_ISS, ISS_instr[25:23]}];
        INIT_hot   <= ISS_hot;
        INIT_rd    <= ISS_rd;
        INIT_slot  <= ISS_slot;
    end : BIG_INIT

    //3 imms rn
    logic  ISS_isICMPI;
    assign ISS_isICMPI = (ISS_instr[4:2] == 3'b100) & (ISS_instr[10:8] == 3'b110);
    always_ff @(posedge clk) begin : IMM_PICK
        unique case (ISS_instr[31:29])
            3'b011:  INIT_imm <= {{19{ISS_instr[16]}}, ISS_instr[16:4]};
            3'b100:  INIT_imm <= {32{ISS_isICMPI}} & {{18{ISS_instr[28]}}, ISS_instr[28:23], ISS_instr[16:11], ISS_instr[1:0]};
            3'b110:  INIT_imm <= ISS_instr[0] ? {{16{ISS_instr[16]}}, ISS_instr[16:1]} : {ISS_instr[16:1], 16'h0};
            default: INIT_imm <= 32'h0;
        endcase
    end : IMM_PICK

    logic  [0:0] ISS_cnt_inst, cnt_pend;
    assign ISS_cnt_inst = isINIT_valid & ~|ISS_hold & (ISS_instr[31:28] == 4'b1011);

    always_ff @(posedge clk) begin : CNT_UPD
        if (ISS_cnt_inst) begin
            cnt_pend <= 1'b0; //feels weird writing it here
        end
    end : CNT_UPD

    //=> RSV (Reserve) <=//
    //|
    //[---- branch thingy
    //RSV is a bit of an interesting stage too, it doesn't add a latency to
    //overall SAM, and it runs in parallel to the CONST however it is not
    //inherently connected to INIT, so i decided to give it a separate header.
    //So here happens all cmp logic, and doesn't matter what happens next or
    //before or now, it just does its cmp thing and then frees the pack up
    logic  [5:0] cnt_val;
    logic  [6:0] cnt_sum [0:15];
    logic  [5:0] cnt_nxt [0:15];
    assign cnt_val = (INIT_instr[24:23] == 2'b00) ? 6'd2 : {{5{INIT_instr[24]}}, INIT_instr[24] ^ INIT_instr[23]};

    //Sum up cnt with PACKs_cnt, and floor to zero if its below zero
    always_comb begin : CNT_FLOOR
        for (int i = 0; i < 16; i++) begin
            cnt_sum[i] = {1'b0, INIT_cnt[i]} + {cnt_val[5], cnt_val};
            cnt_nxt[i] = (cnt_val[5] & cnt_sum[i][6]) ? 6'h0 : cnt_sum[i][5:0];
        end
    end : CNT_FLOOR

    always_comb begin : CNT_SELECT
        for (int i = 0; i < 16; i++) begin
            cnt_sel[i] = 1'b0;
            unique case (INIT_instr[27:25]) //idk why am i using unique case
                3'b000: cnt_sel[i] = 1'b1;
                3'b001: cnt_sel[i] = INIT_cnt[i] != 6'h0;
                3'b010: cnt_sel[i] = INIT_cnt[i] == 6'h0 & INIT_trus[i];
                3'b011: cnt_sel[i] = INIT_cnt[i] != 6'h0 | INIT_trus[i];
                3'b100: cnt_sel[i] = INIT_cnt[i] == 6'h1;
                default: ;
            endcase
            cnt_sel[i] = cnt_sel[i] & INIT_msk[i];
            cnt_on[i]  = INIT_msk[i] & (INIT_cnt[i] == 6'h0);
            cnt_aft[i] = INIT_msk[i] & (cnt_sel[i] ? INIT_instr[24] & ~|INIT_cnt[i][5:2] & (INIT_instr[23] ? ~&INIT_cnt[i][1:0] : ~INIT_cnt[i][1]) : (INIT_cnt[i] == 6'h0));
        end
    end : CNT_SELECT

    assign cf_res = INIT_fire & (INIT_instr[31:29] == 3'b101);
    assign cf_end = cf_res & (INIT_instr[28:26] == 3'b011);
    assign cf_pc  = (INIT_instr[28:26] == 3'b010) ? INIT_ret : INIT_instr[22:0];

    logic [0:0]  RSV_res, RSV_end, RSV_jmp, RSV_upd;
    logic [4:0]  RSV_pack;
    logic [5:0]  RSV_nxt [0:15];
    logic [15:0] RSV_sel, RSV_aft;
    logic [22:0] RSV_pc;
    logic [31:0] RSV_hot;
    always_ff @(posedge clk) begin : RSV_CRRY
        RSV_res  <= cf_res;
        RSV_end  <= cf_end;
        RSV_jmp  <= cf_res & ~INIT_instr[28] & ~&INIT_instr[27:26];
        RSV_upd  <= cf_res &  INIT_instr[28];
        RSV_pc   <= cf_pc;
        RSV_hot  <= INIT_hot;
        RSV_pack <= INIT_pack;
        RSV_sel  <= cnt_sel;
        RSV_aft  <= cnt_aft;
        RSV_nxt  <= cnt_nxt;
    end : RSV_CRRY

    //=> JMP (Jump) <=//
    //So i don't think i need to explain why i added one more for branch
    //decision.
    logic  [0:0] jmp_wr;
    assign jmp_wr = RSV_jmp | (RSV_upd & ~|RSV_aft);

    always_ff @(posedge clk or negedge rst_n) begin : JMP_CRRY
        if (!rst_n) begin
            JMP_pcw <= 32'h0;
            JMP_stw <= 32'h0;
        end else begin
            JMP_pcw <= RSV_hot & {32{jmp_wr}};
            JMP_stw <= RSV_hot & {32{RSV_res}};
            JMP_end <= RSV_end;
            JMP_pc  <= RSV_pc;
        end
    end : JMP_CRRY

    generate
        for (lane = 0; lane < 16; lane++) begin : CNT_LN
            (* ram_style = "distributed" *) logic [5:0] PACKs_cnt [0:31];
            initial begin
                for (int k = 0; k < 32; k++) begin
                    PACKs_cnt[k] = 6'h0;
                end
            end
            always_ff @(posedge clk) begin : CNT_WR
                if (RSV_end | (RSV_upd & RSV_sel[lane])) begin
                    PACKs_cnt[RSV_pack] <= RSV_end ? 6'h0 : RSV_nxt[lane];
                end
            end : CNT_WR
            assign cnt_rd[lane] = PACKs_cnt[PACK_ISS];
        end : CNT_LN
    endgenerate

    //=> CONST (Constant) <=//
    //Choose between consts or reg read

    //10 constant values, each for integer and float equivalent
    //And 4 uniforms per int and efp too
    //Honestly its just that LUTRAM of that size is at least 32 entries so might as well
    //Also PACK_ID and GUCH_ID are only for int mode, first of all they need like
    //150LUTs to implemnt in efp, and second they are kinda useless in efp, at
    //least i assume so.
    //Also UNIF looks cooler than CONSTs so im keepign it
    (* ram_style = "distributed" *) logic [31:0] UNIF [0:31];
    initial begin
        UNIF[0]  = 32'h0000_0001; //48 int 1
        UNIF[1]  = 32'hFFFF_FFFF; //49 int -1
        UNIF[2]  = 32'h0000_0002; //50 int 2
        UNIF[3]  = 32'h0000_0004; //51 int 4
        UNIF[4]  = 32'h0000_0008; //52 int 8
        UNIF[5]  = 32'h0000_0010; //53 int 16, total number of lanes
        UNIF[6]  = 32'h0000_00FF; //54 int 255
        UNIF[7]  = 32'h0000_FFFF; //55 int 0xFFFF
        UNIF[8]  = 32'h0000_001F; //56 int 31
        UNIF[9]  = 32'h0000_0000; //57 int U0
        UNIF[10] = 32'h0000_0000; //58 int U1
        UNIF[11] = 32'h0000_0000; //59 int U2
        UNIF[12] = 32'h0000_0000; //60 int U3
        UNIF[13] = 32'h0000_0000; //61 int GUCH_ID
        UNIF[14] = 32'h0000_0000; //62 int PACK_ID
        UNIF[15] = 32'h0000_0000; //63 int 0 / discard
        UNIF[16] = 32'h4000_0000; //48 efp 1.0
        UNIF[17] = 32'hC000_0000; //49 efp -1.0
        UNIF[18] = 32'h3F00_0000; //50 efp 0.5
        UNIF[19] = 32'h4100_0000; //51 efp 2.0
        UNIF[20] = 32'h3E00_0000; //52 efp 0.25
        UNIF[21] = 32'h4200_0000; //53 efp 4.0
        UNIF[22] = 32'h3D45_F307; //54 efp 1/(2pi)
        UNIF[23] = 32'h4071_5476; //55 efp log2(e)
        UNIF[24] = 32'h3F62_E430; //56 efp ln2
        UNIF[25] = 32'h0000_0000; //57 efp U0
        UNIF[26] = 32'h0000_0000; //58 efp U1
        UNIF[27] = 32'h0000_0000; //59 efp U2
        UNIF[28] = 32'h0000_0000; //60 efp U3
        UNIF[29] = 32'h3801_0101; //61 efp 1/255
        UNIF[30] = 32'h47FE_0000; //62 efp 255.0
        UNIF[31] = 32'h0000_0000; //63 efp 0 / discard
    end

    //UNIFs are written at the kernel launch by MM
    always_ff @(posedge clk) begin : UNIF_UNIF
        if (UNIF_new) begin
            UNIF[UNIF_addr] <= UNIF_data;
        end
    end : UNIF_UNIF

    //Plain OR just works here since one side is always zero, its p nice.
    logic [31:0] const_a, const_b, const_c;
    always_ff @(posedge clk) begin
        const_a <= UNIF[{INIT_efp, INIT_a[3:0]}] | (INIT_islna ? INIT_ln : 32'h0);
        const_b <= UNIF[{INIT_efp, INIT_b[3:0]}] | (INIT_islnb ? INIT_ln : 32'h0) | INIT_imm;
        const_c <= UNIF[{INIT_efp, INIT_c[3:0]}] | (INIT_islnc ? INIT_ln : 32'h0);
    end

    (* keep = "true" *) logic [0:0] CONST_vanq_a [0:15], CONST_vanq_b [0:15], CONST_vanq_c [0:15];
    (* keep = "true" *) logic [1:0] CONST_sel_a  [0:15], CONST_sel_b  [0:15], CONST_sel_c  [0:15];
    logic [0:0]  isGUCH_IDa, isGUCH_IDb, isGUCH_IDc;
    logic [0:0]  CONST_fire, CONST_abs_a, CONST_tertru;
    logic [1:0]  CONST_slot;
    logic [4:0]  CONST_pack;
    logic [5:0]  CONST_rd;
    logic [31:0] CONST_instr;
    logic [15:0] CONST_msk;
    logic [15:0] CONST_trus;
    logic [15:0][1:0] CONST_cmpoison;
    always_ff @(posedge clk) begin
        for (int i = 0; i < 16; i++) begin
            CONST_vanq_a[i] <= INIT_vanq_a;
            CONST_vanq_b[i] <= INIT_vanq_b;
            CONST_vanq_c[i] <= INIT_vanq_c;

            CONST_sel_a[i] <= INIT_a[5:4];
            CONST_sel_b[i] <= INIT_b[5:4];
            CONST_sel_c[i] <= INIT_c[5:4];
        end

        isGUCH_IDa  <= INIT_isGUCH_IDa;
        isGUCH_IDb  <= INIT_isGUCH_IDb;
        isGUCH_IDc  <= INIT_isGUCH_IDc;

        CONST_fire  <= INIT_fire;
        CONST_pack  <= INIT_pack;
        CONST_instr <= INIT_instr;
        CONST_msk   <= cnt_on;
        CONST_trus  <= INIT_trus;
        CONST_cmpoison <= INIT_cmpoison;
        CONST_rd    <= INIT_rd;
        CONST_slot  <= INIT_slot;
        CONST_abs_a <= (INIT_instr[31:29] == 3'b000) & INIT_instr[2];
        CONST_tertru <= (INIT_instr[31:29] == 3'b111) & INIT_instr[4] & ~|INIT_instr[3:1];
    end

    //=> REG (Register) <=//
    //Register this shit, for every lane mind you
    //Also bigass decoder for every GUCH signal
    logic [33:0] a [0:15], b [0:15], c [0:15];
    logic [0:0]  REG_fire;
    logic [1:0]  REG_slot;
    logic [4:0]  REG_pack;
    logic [5:0]  REG_rd;
    logic [31:0] REG_instr;
    logic [15:0] REG_msk;
    logic [15:0] REG_trus;
    always_ff @(posedge clk) begin : READ
        for (int i = 0; i < 16; i++) begin
            if (CONST_vanq_a[i] | &CONST_sel_a[i]) begin
                unique case (CONST_sel_a[i])
                    2'b00: a[i] <= PACK_rdata[i][0];
                    2'b01: a[i] <= PACK_rdata[i][1];
                    2'b10: a[i] <= PACK_rdata[i][2];
                    2'b11: a[i] <= {{2{CONST_tertru}} & CONST_cmpoison[i], const_a | (isGUCH_IDa ? 32'(i) : 32'h0)};
                endcase
            end
            if (CONST_abs_a) begin
                a[i][31] <= 1'b0;
            end
            if (CONST_vanq_b[i] | &CONST_sel_b[i]) begin
                unique case (CONST_sel_b[i])
                    2'b00: b[i] <= PACK_rdata[i][0];
                    2'b01: b[i] <= PACK_rdata[i][1];
                    2'b10: b[i] <= PACK_rdata[i][2];
                    2'b11: b[i] <= {2'b00, const_b | (isGUCH_IDb ? 32'(i) : 32'h0)};
                endcase
            end
            if (CONST_vanq_c[i] | &CONST_sel_c[i]) begin
                unique case (CONST_sel_c[i])
                    2'b00: c[i] <= PACK_rdata[i][0];
                    2'b01: c[i] <= PACK_rdata[i][1];
                    2'b10: c[i] <= PACK_rdata[i][2];
                    2'b11: c[i] <= {2'b00, const_c | (isGUCH_IDc ? 32'(i) : 32'h0)};
                endcase
            end
        end

        REG_fire  <= CONST_fire;
        REG_pack  <= CONST_pack;
        REG_instr <= CONST_instr;
        REG_msk   <= CONST_msk;
        REG_trus  <= CONST_trus;
        REG_rd    <= CONST_rd;
        REG_slot  <= CONST_slot;
    end : READ

    logic  REG_isMEM, REG_isPUSH, REG_multi;
    assign REG_isMEM  = REG_instr[31:29] == 3'b011;
    assign REG_isPUSH = REG_isMEM & REG_instr[3] & ~REG_instr[2];
    assign REG_multi  = REG_isMEM & REG_instr[3] &  REG_instr[2];

    always_comb begin : TO_COAL
        new_mem  = REG_fire & REG_isMEM;
        for (int i = 0; i < 16; i++) begin
            ras[i] = a[i][31:0];
        end
        mem_data = c;
        //some bs for multi and regular low 2bits for everything else
        imm13    = {REG_instr[16:6], REG_multi ? {REG_instr[5] & ~REG_instr[4], 1'b0} : REG_instr[5:4]};
        mem_op   = REG_instr[2:0];
        mem_msk  = REG_msk;
        mem_PACK = REG_pack;
        mem_rd   = REG_rd;
        mem_slot = REG_slot;
        //00 : x4
        //01 : x3
        //10 : x2 hi
        //11 : x2 lo
        //x3 is kinda useless tho, words has to be 4 words apart which yeah
        //ain't really good, wait why am i talking like i can't fix it, well
        //ofc i can but i don't think i should too much logic for almost nothing
        mem_size = {2{REG_multi}} & {~REG_instr[5], REG_instr[5] | ~REG_instr[4]};
    end : TO_COAL

    //its gonna be a long ride
    logic [8:0] dec_cexp;
    logic [5:0] dec_int_sh;
    logic [4:0] dec_inmode;
    logic [6:0] dec_OPMODE2, dec_OPMODE3;
    logic [3:0] dec_ALUMODE3;
    logic [1:0] dec_secret_code;
    logic [0:0] dec_efp_op, dec_int_op, dec_int_mul, dec_signed, dec_neg_p, dec_neg_c;
    logic [0:0] dec_sh_shr, dec_sh_var, dec_abs_efp, dec_sat_01;
    //Alright so this little guy was a DECODER_JR previosely, but now im
    //realizing that its a DECODER_MJ. Just feels better to decode in
    //always_comb, additionally signals are avaliable straight away so its
    //simpler too. And yes this is very scary, but its actually just decoding
    //if instructions and turning it into GUCH signals.
    always_comb begin : DECODER_MJ
        dec_efp_op      = 1'b0;
        dec_int_op      = 1'b1;
        dec_int_mul     = 1'b0;
        dec_signed      = 1'b0;
        dec_neg_p       = 1'b0;
        dec_neg_c       = 1'b0;
        dec_sh_shr      = 1'b0;
        dec_sh_var      = 1'b0;
        dec_abs_efp     = 1'b0;
        dec_sat_01      = 1'b0;
        dec_secret_code = 2'b00;
        dec_int_sh      = 6'd25;
        dec_cexp        = 9'd28;
        dec_inmode      = 5'b00000;
        dec_OPMODE2     = 7'b0001100;
        dec_OPMODE3     = 7'b0010011;
        dec_ALUMODE3    = 4'b0000;
        unique case (CONST_instr[31:29])
            3'b000: begin //FMA
                {dec_efp_op, dec_int_op} = 2'b10;
                dec_int_sh  = 6'd0;
                dec_OPMODE2 = 7'b1010101;
                dec_OPMODE3 = 7'b0011100;
                {dec_neg_p, dec_neg_c} = CONST_instr[4:3];
                {dec_abs_efp, dec_sat_01} = CONST_instr[1:0];
            end
            3'b001: begin //IFMA
                dec_int_mul = 1'b1;
                dec_int_sh  = 6'd45 - {1'b0, CONST_instr[28:24]};
                dec_cexp    = 9'd52 - {4'b0, CONST_instr[28:24]};
                dec_OPMODE2 = 7'b1010101;
                dec_OPMODE3 = 7'b0010101;
                {dec_signed, dec_neg_c, dec_neg_p} = CONST_instr[4:2];
            end
            3'b100: begin //GUCH
                unique case (CONST_instr[4:2])
                    3'b000: begin //FCMP
                        {dec_efp_op, dec_int_op} = 2'b10;
                        dec_int_sh  = 6'd0;
                        dec_cexp    = 9'd28 - {{5{CONST_instr[28]}}, CONST_instr[28:25]};
                        dec_OPMODE2 = 7'b1010101;
                        dec_OPMODE3 = 7'b0011100;
                        dec_secret_code = CONST_instr[24:23];
                        {dec_neg_p, dec_neg_c} = {CONST_instr[1], ~CONST_instr[0]};
                    end
                    3'b001: begin //IMMAD
                        dec_int_mul = 1'b1;
                        dec_int_sh  = 6'd45;
                        dec_cexp    = 9'd52;
                        dec_OPMODE2 = 7'b1010101;
                        dec_OPMODE3 = 7'b0010101;
                        {dec_signed, dec_neg_p, dec_neg_c} = {CONST_instr[1], ~CONST_instr[1], CONST_instr[0]};
                    end
                    3'b010: begin //LOMUL
                        dec_int_mul = 1'b1;
                        dec_signed  = 1'b1;
                        dec_int_sh  = 6'd45 - {1'b0, CONST_instr[9:5]};
                        dec_cexp    = 9'd127;
                        dec_OPMODE2 = 7'b1010101;
                        dec_OPMODE3 = 7'b0010101;
                    end
                    3'b011: begin //HIMUL
                        dec_int_sh  = 6'd37;
                        dec_cexp    = 9'd52;
                        dec_inmode  = 5'b00110;
                        dec_OPMODE2 = 7'b1010101;
                        dec_OPMODE3 = 7'b0010000;
                        dec_neg_p   = 1'b1;
                    end
                    3'b100: begin //ALU aka minor GUCH ops
                        unique casez (CONST_instr[10:5]) //casez allows for ?? in cases which means "dgaf about those"
                            6'b000000: ; //ADD
                            6'b000001: dec_ALUMODE3 = 4'b0011; //SUB
                            6'b000010: dec_ALUMODE3 = 4'b1100; //AND
                            6'b000011: {dec_OPMODE3, dec_ALUMODE3} = {7'b0011011, 4'b1100}; //OR
                            6'b000100: dec_ALUMODE3 = 4'b0100; //XOR
                            6'b000101: begin //PREMUL
                                dec_int_sh  = 6'd21;
                                dec_cexp    = 9'd127;
                                dec_OPMODE2 = 7'b1010101;
                                dec_OPMODE3 = 7'b0010000;
                                dec_neg_p   = 1'b1;
                            end
                            6'b0010??, 6'b0011??: begin //SHL SHR SRA, SHLI SHRI SRAI
                                dec_inmode  = 5'b00010;
                                dec_OPMODE3 = 7'b0010000;
                                dec_sh_var  = ~CONST_instr[7];
                                dec_sh_shr  = |CONST_instr[6:5];
                                unique case (CONST_instr[6:5])
                                    2'b00: {dec_int_sh, dec_cexp} = {6'd25 + {1'b0, CONST_instr[15:11] & {5{CONST_instr[7]}}}, 9'd127};
                                    2'b01: {dec_int_sh, dec_cexp} = {6'd45 - {1'b0, CONST_instr[15:11] & {5{CONST_instr[7]}}}, 9'd52};
                                    2'b10: {dec_int_sh, dec_cexp} = {6'd29 - {1'b0, CONST_instr[15:11] & {5{CONST_instr[7]}}}, 9'd36};
                                    2'b11: ;
                                endcase
                                if (|CONST_instr[6:5]) begin
                                    dec_OPMODE2 = 7'b1010101;
                                end
                            end
                            6'b010000: begin //I2F
                                dec_int_op  = 1'b0;
                                dec_int_sh  = 6'd32;
                                dec_cexp    = 9'd36;
                                dec_inmode  = 5'b00010;
                                dec_OPMODE2 = 7'b1010101;
                                dec_OPMODE3 = 7'b0010000;
                            end
                            6'b0101??: begin //F2I
                                dec_efp_op  = 1'b1;
                                dec_int_sh  = 6'd44;
                                dec_cexp    = 9'd75;
                                dec_inmode  = 5'b00010;
                                dec_OPMODE2 = 7'b1010101;
                                dec_OPMODE3 = 7'b0010000;
                                dec_secret_code = CONST_instr[6:5];
                            end
                            6'b1?0???: begin //ICMP
                                dec_int_sh   = 6'd24;
                                dec_ALUMODE3 = 4'b0011;
                                dec_signed  = CONST_instr[7];
                                dec_secret_code = CONST_instr[6:5];
                            end
                        endcase
                    end
                endcase
            end
            default: ;
        endcase
    end : DECODER_MJ

    //Bundle by offsets, s expected SAM_reqs is very useful
    logic [16:0] zero_off;
    logic [9:0]  one_off; //inmode last 5bits
    //dly inmode1 for inmode2
    logic [4:0]  INMODE2;
    logic [0:0]  int_mul;
    logic [6:0]  OPMODE2;
    logic [10:0] five_off; //OPMODE3, ALUMODE3
    logic [1:0]  secret_code;
    logic [0:0]  abs_efp;
    logic [0:0]  sat_01;
    logic [32:0] late_off [0:13];
    logic [3:0]  XMU_opcode;
    logic [7:0]  XMU_sh_base;
    logic [0:0]  XMU_efp, XMU_signed;
    logic [2:0]  XMU_cond;
    logic [15:0] XMU_trus;
    always_ff @(posedge clk) begin : DECODER_JR
        zero_off    <= {dec_cexp, dec_int_sh, dec_int_op, dec_efp_op};
        late_off[0] <= {dec_sat_01, dec_abs_efp, dec_secret_code, dec_OPMODE3, dec_ALUMODE3, dec_OPMODE2, dec_int_mul,
                        dec_inmode, dec_sh_var, dec_sh_shr, dec_signed, dec_neg_c, dec_neg_p};

        //Moved XMU decoding to here, bc no point in decoding it along with GUCH ops
        unique case (CONST_instr[31:29])
            3'b010:  XMU_opcode <= CONST_instr[4:1]; //idk why did i expect to decode XMU_opcode per XMU variant
            3'b011:  XMU_opcode <= 4'b1010;
            3'b111:  XMU_opcode <= 4'b1100;
            default: XMU_opcode <= 4'b0000;
        endcase
        XMU_efp    <= CONST_instr[0];
        XMU_signed <= CONST_instr[5] | &CONST_instr[4:1]; //rc[0] is signed
        XMU_cond   <= REG_instr[3:1];
        XMU_trus   <= REG_trus;
        //21 for COS/SIN, 23 for EXP2, ATAN and FRACT, conf for KURV, rest
        //doesn't case, which allows for this neat ternary, atp its not
        //ternary, like i abused ternary so much in my life. Also SIN/COS
        //share last 3bits which is nice.
        XMU_sh_base <= (CONST_instr[3:1] == 3'b100) ? 6'd21 : (CONST_instr[3:1] == 4'b111) ? KURV_CONF[23:16] : 8'd23;

        //My branching encoding is cool, which is true for most of my things
        //ill be honest. Essentially one opcode for CNT, which manipulates cnt
        //for lanes, by inc/dec them, only lanes whos cnt is zero are taken
        //seriosely, otherwise their wb is just ignored. And so there is
        //basically a select for cnt for each lane, and if cond for that sel
        //is true the encoded amount is added to them. For lanes where its
        //false, nothing happens. And so from only that (and target bits)
        //All those instructions can be created, just read the isa

        //So this is a really cool thing, this is basically a 13 DLY stages.
        //Just read it, no need for words.
        for (int k = 1; k < 14; k++) begin
            late_off[k] <= late_off[k - 1];
        end
    end : DECODER_JR

    always_comb begin : DLY //this guy looks really small somehow
        one_off = late_off[1][9:0];
        INMODE2 = late_off[2][9:5];
        int_mul = late_off[3][10];
        OPMODE2 = late_off[4][17:11];
        five_off = late_off[5][28:18];
        secret_code = late_off[11][30:29];
        abs_efp = late_off[12][31];
        sat_01 = late_off[13][32];
    end : DLY

    //So since there are only 2 XMU-Ts and 12 operands i gotta resolve this
    //somehow. My solution is plain shift delayed register shift, essentially it
    //happens in 6cycles and in each cycle 2operands are loaded into XMU-T's
    //pipeline next one shifti nto it through operands. So this isn't too bad,
    //however there is an atan that takes two iterations, first is 1/x, second
    //is atan(x), explained in the XMU-Ts comment somewhere. Essentially
    //solution is easy, send atan original ops on 12cycles delay so it arrives
    //just for the atan start.
    logic  [0:0]  DRN_new, DRN_act;
    logic  [33:0] DRN_a [0:15];
    logic  [3:0]  DRN_cnt;
    logic  [3:0]  DRN_opcode;
    logic  [7:0]  DRN_sh_base;
    logic  [28:0] DRN_tag;
    assign DRN_new = REG_fire & (REG_instr[31:29] == 3'b010) & (~REG_instr[4] | (REG_instr[3] & ~REG_instr[1]));
    assign DRN_act = |DRN_cnt;

    always_ff @(posedge clk or negedge rst_n) begin : DRN_CNT
        if (!rst_n) begin
            DRN_cnt <= 4'd0;
        end else begin //set, dec or stop
            DRN_cnt <= DRN_new ? 4'd8 : DRN_act ? DRN_cnt - 4'd1 : 4'd0;
        end
    end : DRN_CNT

    //So i fixed wb collision between XMU-M and GUCH, but XMU-T has the arctan
    //loop and every other op too. So solution is kinda simple actually
    //- blackout, 11cycles for regular op and 24 cycles for atan loop after firing, issuer simply can't
    //issue, thats it, no collision
    always_ff @(posedge clk or negedge rst_n) begin : BLKOUT
        if (!rst_n) begin
            WB_blkout <= 20'h0;
        end else begin
            WB_blkout <= {1'b0, WB_blkout[19:1]} | {DRN_new & (REG_instr[4:1] == 4'b0101), 12'h0, DRN_new & (REG_instr[4:1] != 4'b0101), 3'h0, C_Q_blk, 2'h0};
        end
    end : BLKOUT

    always_ff @(posedge clk or negedge rst_n) begin : PACK_BLKOUT
        if (!rst_n) begin
            PACKs_blkout <= 32'h0;
        end else begin
            PACKs_blkout <= blkout_nxt;
        end
    end : PACK_BLKOUT

    //thats a precomp for rdy matrix
    always_comb begin : RDY_COMB
        for (int k = 0; k < 32; k++) begin
            blkout_nxt[k] = (~PACKs_isXMUT[k] & WB_blkout[5'(PACKs_cnfq[k])]) | (PACKs_isMEM[k] & Q_Q_full);

            rdy_used[k] = PACKs_used[k] & ~wb_done[k] & ~XMUT_done[k];
            rdy_nxt[k] = ~iss_win[k]
                            & (PACKs_sts[k] == WAITING)
                            &~|(PACKs_blk[k] & rdy_used[k])
                            &~(needs_slot[k] & &rdy_used[k])
                            &~blkout_nxt[k];
            //okay im done aligning ts
        end
    end : RDY_COMB

    always_ff @(posedge clk or negedge rst_n) begin : RDY_PRE
        if (!rst_n) begin
            PACKs_rdy <= 32'h0;
            XMUT_rdy  <= 32'h0;
        end else begin
            PACKs_rdy <= rdy_nxt & ~PACKs_isXMUT;
            XMUT_rdy  <= rdy_nxt &  PACKs_isXMUT;
        end
    end : RDY_PRE

    always_ff @(posedge clk) begin : DRN
        for (int i = 0; i < 14; i++) begin
            DRN_a[i] <= DRN_new ? a[i] : DRN_a[i + 2];
        end //load on new drn
        if (DRN_new) begin
            DRN_a[14]   <= a[14];
            DRN_a[15]   <= a[15];
            DRN_opcode  <= XMU_opcode;
            DRN_sh_base <= XMU_sh_base;
            DRN_tag     <= {REG_pack, REG_rd, REG_slot, REG_msk};
        end
    end : DRN

    logic [0:0]  XMUT_atan, XMUT_last, XMUT_rpl;
    logic [33:0] XMUT_a [0:1];
    logic [3:0]  XMUT_opcode;
    logic [7:0]  XMUT_sh_base;
    logic [28:0] XMUT_tag;
    logic [33:0] XMUT_dly [0:1][0:11];
    logic [11:0] ATAN_dly;
    always_ff @(posedge clk or negedge rst_n) begin : XMUT_CTRL
        if (!rst_n) begin
            XMUT_atan <= 1'b0;
            XMUT_last <= 1'b0;
            XMUT_rpl  <= 1'b0;
            ATAN_dly  <= 12'h0;
        end else begin
            XMUT_atan <= DRN_act & (DRN_opcode == 4'b0101);
            XMUT_last <= DRN_cnt == 4'd1;
            XMUT_rpl  <= ATAN_dly[11];
            ATAN_dly  <= {ATAN_dly[10:0], XMUT_atan};
        end
    end : XMUT_CTRL

    always_ff @(posedge clk) begin : XMUT_IN
        for (int i = 0; i < 2; i++) begin
            XMUT_a[i] <= ATAN_dly[11] ? XMUT_dly[i][11] : DRN_a[i];
            XMUT_dly[i][0] <= XMUT_a[i];
            for (int k = 1; k < 12; k++) begin
                XMUT_dly[i][k] <= XMUT_dly[i][k - 1];
            end
        end
        XMUT_opcode  <= ATAN_dly[11] ? 4'b0101 : DRN_opcode;
        XMUT_sh_base <= ATAN_dly[11] ? 8'd23 : DRN_sh_base;
        XMUT_tag     <= DRN_tag;
    end : XMUT_IN

    logic [12:0] ATAN_last;
    logic [17:0] XMUT_fin;
    logic [28:0] ATAN_tag [0:12];
    logic [28:0] XMUT_tags [0:17];
    always_ff @(posedge clk or negedge rst_n) begin : XMUT_VLD
        if (!rst_n) begin
            ATAN_last <= 13'h0;
            XMUT_fin  <= 18'h0;
        end else begin
            ATAN_last <= {ATAN_last[11:0], XMUT_last & XMUT_atan};
            XMUT_fin  <= {XMUT_fin[16:0], ATAN_last[12] | (XMUT_last & ~XMUT_atan)};
        end
    end : XMUT_VLD

    //fuck it we ball. yeah im saying f-word now hell yeah
    //So as im here just decided to do writeback aswell, its cyclic too
    //And different for atan too.
    logic [33:0] XMUT_result [0:1];
    logic [33:0] DRN_res [0:15];
    always_ff @(posedge clk) begin : XMUT_OUT
        ATAN_tag[0]  <= XMUT_tag;
        XMUT_tags[0] <= ATAN_last[12] ? ATAN_tag[12] : XMUT_tag;
        for (int k = 1; k < 13; k++) begin
            ATAN_tag[k] <= ATAN_tag[k - 1];
        end
        for (int k = 1; k < 18; k++) begin
            XMUT_tags[k] <= XMUT_tags[k - 1];
        end
        for (int i = 0; i < 14; i++) begin
            DRN_res[i] <= DRN_res[i + 2];
        end
        DRN_res[14] <= XMUT_result[0];
        DRN_res[15] <= XMUT_result[1];
    end : XMUT_OUT

    logic  [0:0]  XMUT_fire;
    logic  [1:0]  XMUT_slot;
    logic  [4:0]  XMUT_pack;
    logic  [5:0]  XMUT_rd;
    logic  [15:0] XMUT_msk;
    assign XMUT_fire = XMUT_fin[17];
    assign {XMUT_pack, XMUT_rd, XMUT_slot, XMUT_msk} = XMUT_tags[17];

    //To prevent wb clashes i just set XMU_M latency = GUCH latency of wb, bc
    //issuer issues 1 instr per cycle. I do it by just delaying XMU_Ms result
    //by a to fit pad for GUCH, which is 11 stages or just carrying 32bits,
    //aka ~384LUTs in SRLs. And that kinda kills the low-latency advantage of
    //XMU_M, but that doesn't matter like whatsoever bc thats a whole
    //philosophy of a gpu, hide latency by throughput. And thats why i've got
    //shitton of pipeline stages, bc latency doesn't matter here. And i really
    //do like it, im a huge fan of it. I don't say that i don't like CPUs tho,
    //in fact I absolutely love them, unsure yet which one i like more between
    //CPUs and GPUs.
    logic  [30:0] wb_tags [0:13];
    logic  [33:0] XMUM_CRRY [0:15][0:15]; //just noticed that it spells x mum lmao
    logic  [0:0]  REG_isGUCH, REG_isXMUM;
    assign REG_isGUCH = (REG_instr[31:29] == 3'b000) | (REG_instr[31:29] == 3'b001) | (REG_instr[31:29] == 3'b100) | (REG_instr[31:29] == 3'b110) | REG_isPUSH;
    assign REG_isXMUM = ((REG_instr[31:29] == 3'b010) & ~(~REG_instr[4] | (REG_instr[3] & ~REG_instr[1]))) | ((REG_instr[31:29] == 3'b111) & REG_instr[4]);

    logic  [0:0]  wb_fire;
    logic  [4:0]  wb_pack;
    logic  [5:0]  wb_rd;
    logic  [15:0] wb_msk;
    assign wb_fire = wb_tags[13][30];
    assign wb_msk  = wb_tags[13][15:0];
    assign {wb_pack, wb_rd} = wb_tags[13][28:18];

    logic  [3:0] wb_done [0:31], XMUT_done [0:31];
    logic  [31:0] XMUT_pkhot;
    logic  [3:0]  XMUT_slhot;

    logic  [0:0]   wb_coal;
    logic  [1:0]   wb_sel;
    logic  [4:0]   wb_C_tQ;
    logic  [543:0] wb_coal_dat;

    logic  [0:0]   done_vld;
    logic  [4:0]   done_pack;
    logic  [1:0]   done_slot;
    assign done_vld  = wb_tags[11][30] ? ~&wb_tags[11][23:18] : (C_Q_pop & C_Q_hd[29]);
    assign done_pack = wb_tags[11][30] ?   wb_tags[11][28:24] : C_Q_hd[28:24];
    assign done_slot = wb_tags[11][30] ?   wb_tags[11][17:16] : C_Q_hd[17:16];

    logic  [15:0][1:0] wb_cmpoison;
    always_comb begin : CMPOISON
        for (int i = 0; i < 16; i++) begin
            wb_cmpoison[i] = XMUM_CRRY[11][i][33:32];
        end
    end : CMPOISON

    //Barrier between stages has been diffusing lately
    always_ff @(posedge clk) begin : WB_CRRY
        wb_tags[0] <= {REG_fire & (REG_isGUCH | REG_isXMUM), REG_isXMUM, REG_pack, REG_rd, REG_slot, REG_msk};
        for (int i = 1; i < 14; i++) begin //tags in SRL for wb later
            wb_tags[i] <= wb_tags[i - 1];
        end
        //[12] is the free one so i steal it atm
        wb_tags[12] <= C_Q_pop ? {1'b1, 1'b0, C_Q_hd[28:0]} : wb_tags[11];
        wb_sel[1]   <= wb_coal | XMUT_fin[16];
        wb_sel[0]   <= wb_coal | (wb_tags[12][29] & ~XMUT_fin[16]);
        wb_coal_dat <= C_Q_D[wb_C_tQ];
        XMUM_CRRY[0] <= XMUM_result;
        for (int i = 1; i < 12; i++) begin //SRLs too
            XMUM_CRRY[i] <= XMUM_CRRY[i - 1];
        end

        for (int j = 0; j < 4; j++) begin
            XMUT_slhot[j] <= XMUT_tags[14][17:16] == 2'(j);
        end
        for (int k = 0; k < 32; k++) begin
            XMUT_pkhot[k] <= XMUT_fin[14] & ~&XMUT_tags[14][23:18] & (XMUT_tags[14][28:24] == 5'(k));
            for (int j = 0; j < 4; j++) begin
                wb_done  [k][j] <= done_vld & (done_pack == 5'(k)) & (done_slot == 2'(j));
                XMUT_done[k][j] <= XMUT_pkhot[k] & XMUT_slhot[j];
            end
        end

        for (int i = 0; i < 3; i++) begin
            RF_we[i]    <= XMUT_fire ? (XMUT_rd[5:4] == 2'(i))   : wb_fire & (wb_rd[5:4] == 2'(i));
            RF_waddr[i] <= XMUT_fire ? {XMUT_pack, XMUT_rd[3:0]} : {wb_pack, wb_rd[3:0]};
        end
        RF_wmsk <= XMUT_fire ? XMUT_msk : wb_msk;
        for (int i = 0; i < 16; i++) begin
            for (int j = 0; j < 3; j++) begin
                unique case (wb_sel)
                    2'b00: RF_wdata[i][j] <= GUCH_result[i];
                    2'b01: RF_wdata[i][j] <= XMUM_CRRY[11][i];
                    2'b10: RF_wdata[i][j] <= DRN_res[i];
                    2'b11: RF_wdata[i][j] <= wb_coal_dat[34*i +: 34];
                endcase
            end
        end
        //again - 61th register indicated cmp op
        if (wb_fire & (wb_rd == 6'd61)) begin
            PACKs_trus[wb_pack]     <= cmp_tru;
            PACKs_cmpoison[wb_pack] <= wb_cmpoison;
        end
    end : WB_CRRY

    //So data from SAM arrives at like REG+11 on a hit, on a miss god knows
    //when it arrives. So what i do is a lutram fifo, as usual, where entries
    //land on coal output, then can land whenever. If this fifo has entries it
    //will look for empty write slots and for a hit there always will be one
    //at REG+14, so it will just write there. For a miss tho it can easily
    //pile up, so if fifo has more than 8 (out of 32) elements it issues
    //a blackout cycle for every element it has. It also issueing new cycles
    //on new arrival. And blackout is basically a fake instruction that will
    //have a free REG+14 slot at the end. All bc write slots are usually taken
    //by computational power btw.
    //[27:22] PACK, [21:5] lane, [4:0] rd, GA slot at the bottom
    //COAL Q, im going crazy with those qs
    (* ram_style = "distributed" *) logic [29:0]  C_Q   [0:31];
    (* ram_style = "distributed" *) logic [543:0] C_Q_D [0:31]; //data
    logic [4:0] C_tQ, C_nQ, C_hQ;
    logic [0:0] C_Q_emp, C_Q_one, C_Q_pop, C_Q_blk, C_Q_alarm;
    logic [0:0] hole_new, hole_lost;
    logic [9:0] C_Q_blk_lsr;

    logic signed [6:0] LD_owed;

    (* ram_style = "distributed" *) logic [5:0] C_cnt [0:127];
    initial begin
        C_cnt = '{default: '0};
    end
    logic  [0:0]  C_Q_new, C_Q_done, cnt_same;
    logic  [5:0]  cnt_now, C_cnt_aft;
    logic  [29:0] C_Q_hd, C_Q_in;
    assign C_Q_new   = GA_vld & ~&GA_rd;
    assign C_cnt_aft = GA_last ? cnt_now - GA_row : cnt_now + 6'h1;
    assign cnt_same  = C_Q_new & ({DLY2_PACK, DLY2_slot} == {GA_PACK, GA_slot});
    assign C_Q_done  = GA_last ? (cnt_now == GA_row) : &cnt_now;
    assign C_Q_in    = {C_Q_done, GA_PACK, GA_rd, GA_slot, GA_lmsk};

    always_ff @(posedge clk) begin : C_CNTER
        cnt_now <= cnt_same ? C_cnt_aft : C_cnt[{DLY2_PACK, DLY2_slot}];
        if (C_Q_new) begin
            C_cnt[{GA_PACK, GA_slot}] <= C_cnt_aft;
        end
    end : C_CNTER

    (* ram_style = "distributed" *) logic [31:0] C_poison [0:127];
    logic  [15:0][1:0] reg_poison, C_poison_now;
    always_comb begin : REG_POISON
        for (int i = 0; i < 16; i++) begin
            reg_poison[i] = a[i][33:32];
        end
    end : REG_POISON

    always_ff @(posedge clk) begin : C_POISONER
        C_poison_now <= C_poison[{DLY2_PACK, DLY2_slot}];
        if (new_mem & REG_instr[2] & ~&REG_rd) begin
            C_poison[{REG_pack, REG_slot}] <= reg_poison;
        end
    end : C_POISONER

    assign C_Q_one   = (C_nQ == C_hQ);
    assign C_Q_pop   = ~wb_tags[11][30] & ~XMUT_fin[15]   & ~C_Q_emp; //free slot check from wb_done
    assign hole_new  = ~wb_tags[0][30]  & ~XMUT_fin[4]    & ~C_Q_blk_lsr[9];
    assign hole_lost = ~wb_tags[11][30] & ~XMUT_fin[15]   & C_Q_emp;
    assign C_Q_alarm = LD_owed >= 7'sd7;
    assign C_Q_blk   = C_Q_alarm & ~WB_blkout[3];

    always_ff @(posedge clk) begin : C_QER
        if (!rst_n) begin
            C_tQ    <= 5'h0;
            C_nQ    <= 5'h1;
            C_hQ    <= 5'h0;
            C_Q_emp <= 1'b1;
            wb_coal <= 1'b0;
            C_Q_blk_lsr <= 10'h0;
            LD_owed     <= -7'sd11;
        end else begin
            if (C_Q_new) begin
                C_hQ <= C_hQ + 5'h1;
                C_Q  [C_hQ] <= C_Q_in;
                for (int i = 0; i < 16; i++) begin
                    C_Q_D[C_hQ][34*i +: 34] <= {|C_poison_now[i] ? C_poison_now[i] : GA_data[i][33:32], GA_data[i][31:0]};
                end
            end
            C_Q_emp <= ~C_Q_new & (C_Q_emp | (C_Q_pop & C_Q_one));
            if (C_Q_emp | C_Q_pop) begin
                //Flop the fifo for a path, atp i don't think i should mention
                //that i do something for path every time i do it.
                C_Q_hd <= (C_Q_emp | C_Q_one) ? C_Q_in : C_Q[C_nQ];
            end
            wb_coal <= 1'b0;
            if (C_Q_pop) begin
                C_tQ    <= C_nQ;
                C_nQ    <= C_nQ + 5'h1;
                wb_coal <= 1'b1;
                wb_C_tQ <= C_tQ;
            end
            //10 cycle LSR subtracts one from issued bc it stopped being issued
            C_Q_blk_lsr <= {C_Q_blk_lsr[8:0], C_Q_blk};
            //So i had simple counter prev, however this one is eversoslightly
            //better so i just did it.
            //It is a counter too but it counts more stuff so every lost and
            //used holes are considered, it saves like 1 cycle over 45 loads
            //and maybe even cheaper bc there is no subtractor.
            //It adds on a GA_vl and lost hole and subtracts on a C_Q_blk and on new hole.
            LD_owed <= LD_owed + {6'h0, C_Q_new} - {6'h0, C_Q_blk} - {6'h0, hole_new} + {6'h0, hole_lost};
        end
    end : C_QER

    //=> SHTI (Showtime) <=//
    //Showtime babyy, what a name btw
    logic [33:0] GUCH_result [0:15];
    logic [33:0] XMUM_result [0:15];
    logic [15:0] cmp_tru;
    generate
        for (lane = 0; lane < 16; lane++) begin
            GUCH GUCH (
                .clk(clk),

                .efp_op(zero_off[0]), .int_op(zero_off[1]), .int_mul(int_mul), .cmp_signed(one_off[2]),
                .neg_p(one_off[0]), .neg_c(one_off[1]), .sat_01(sat_01), .abs_int(1'b0), .abs_efp(abs_efp),
                .sh_shr(one_off[3]), .sh_var(one_off[4]),

                .secret_code(secret_code),
                .int_sh(zero_off[7:2]),

                .cexp_const(zero_off[16:8]),
                .OPMODE2(OPMODE2), .OPMODE3(five_off[10:4]),
                .INMODE1(one_off[9:5]), .INMODE2(INMODE2),
                .ALUMODE3(five_off[3:0]),

                .a(a[lane][31:0]), .b(b[lane][31:0]), .c(c[lane][31:0]),
                .poison(XMUM_CRRY[9][lane][33:32]),

                .result(GUCH_result[lane]),
                .cmp_tru(cmp_tru[lane])
            );
        end
        for (lane = 0; lane < 16; lane++) begin //6 XMU-Ms per SAM; limited by LUTs(something exciting is coming up, so might expand to 12 soon))) alr i did expand it to twelve, also this comment is getting unreseanably long, which is a bad thing, or a good thing i don't know, but it certainly feels great to type it
            XMU_M XMU_M (
                .clk(clk),

                .efp_op(XMU_efp), .signed_op(XMU_signed),
                .opcode(XMU_opcode[2:0]),
                .a(a[lane]), .b(b[lane]), .c(c[lane]),
                .cmp_tru(XMU_trus[lane]), .ter_cond(XMU_cond),

                .result(XMUM_result[lane])
            );
        end
        for (lane = 0; lane < 2; lane++) begin //2 XMU_Ts per SAM; limited by BRAM reads, bc TBL has only 2 72bit reads per cycle
            XMU_T XMU_T(
                .clk(clk),

                .a(XMUT_a[lane]),
                .opcode(XMUT_opcode),
                .sh_base(XMUT_sh_base),
                .kurv_thr(KURV_CONF[15:9]),
                .kurv_signed(KURV_CONF[8]),
                .kurv_oexp(KURV_CONF[7:0]),

                .arctan_loop(XMUT_rpl & XMUT_a[lane][30]),

                .rom_addr(rom_addr[lane]),
                .rom_data(TBL_data[lane]),

                .result(XMUT_result[lane])
            );
        end
    endgenerate
endmodule
