module SAM (
    //SAM - Scheduler and Arbiter Monolith
    input logic clk,
    input logic rst_n, //rst is back, idk how to feel about it

    //23bits for 32MB of SDRAM
    output logic [22:0] PC,
    output logic [4:0]  PACK_PC;
    //fixed 32bit instructions, i think its nice
    input  logic [31:0] MM_instr,
    input  logic new_instr //set to 1 when new instruction has been loaded
    output logic acc_instr; //accepted instr
);

    //=> ISS (Issue) <=//
    //Decode and fetch instruction instruction, choose PACK, and then issue.

    //Each GUCH(or XMUs) gets its own set of regs, 48 32bit regs to be precise.
    //They stored accross 3 banks of 16 registers
    //RF - register file
    logic [8:0]  RF_raddr [0:2];
    logic [8:0]  RF_waddr [0:2];
    logic [0:0]  RF_we    [0:2]; //holy moly its legal
    logic [11:0] RF_wmsk;
    logic [31:0] RF_wdata [0:11][0:2];
    logic [31:0] PACK_regs[0:11][0:2];

    genvar lane, bank;
    generate
        for (lane = 0; lane < 12; lane++) begin : LANE
            for (bank = 0; bank < 3; bank++) begin : BANK
                (* ram_style = "block" *) logic [31:0] mem [0:511];
                always_ff @(posedge clk) begin
                    if (RF_we[bank] & RF_wmsk[lane]) begin
                        mem[RF_waddr[bank]] <= RF_wdata[lane][bank]; //write
                    end
                    PACK_regs[lane][bank] <= mem[RF_raddr[bank]]; //read
                end : BANK
            end : LANE
        end
    endgenerate


    typedef enum logic [1:0] {
        FREE,
        FETCH,
        INSTR,
    } PACK_sts;
    //So in SIMT PACKs can issue instruction even if previos issue of that
    //exact PACK hasn't finished. The only issue is the hazard of using
    //register that hasn't been written yet but should have been. Write-use or
    //whatever its called. I solve it by having a buffer of two rd registers
    //that are in the pipeline and if PACK wants to issue an instruction it
    //has to make sure they don't collide. 5 bits to address a PACK btw
    //My encoding is (85 total bits):
    logic [31:0] PACKs_instrs  [4:0];
    logic [22:0] PACKs_PCs     [4:0];
    logic [11:0] PACKs_msks    [4:0];     //valid/invalid mask for each GUCH for divergence
    PACK_sts     PACKs_sts     [4:0];    //states: free / needs fetch / instr buffered
    logic [1:0]  PACKs_used    [4:0];   //Whether rd register is valid or nah
    logic [1:0][5:0] PACKs_rds [4:0];  //2 rds i've been talking about
    logic [1:0]  PACKs_blk     [4:0]; //2 per pack, whether instr was loaded or blocked
    logic [5:0]  PACKs_waitrd [0:31]; //registers of PACK thats pending
    logic [5:0]  PACKs_waitra [0:31];
    logic [5:0]  PACKs_waitrb [0:31];
    logic [5:0]  PACKs_waitrc [0:31];
    logic [1:0]  PACKs_conf   [0:31];

    logic [31:0] needs_slot;
    logic [1:0]  ISS_hold;

    //just a big mux on operands, every flag i could possibly need(for now)
    logic [5:0] instr_rd, instr_ra, instr_rb, instr_rc;
    logic [0:0] FMA_instr, IFMA_instr, XMU_instr, MEM_instr, GUCH_instr;

    //ALU here is misc GUCH ops, like i2f, add/sub shift etc
    logic [5:0] alu_op;
    assign alu_op = instr[10:5];

    logic  ALU_cmp, ALU_rb;
    assign ALU_cmp =  alu_op[5:3] == 3'b100;
    assign ALU_rb  = (alu_op[5:3] == 3'b000) | (alu_op[5:2] == 4'b0010) | ALU_cmp;

    //So it was pretty bad just now, but I realized that my ISA kinda sucked,
    //so I re-encoded everything, now every register is in the same field. But
    //sometimes some else can be in place of those registers, as suggested by
    //those signals below. Turns out it drastically improves the decoding,
    //from 91LUTs to 24LUTs of muxes, but it might be a little bit more
    //confusing, but i would consider it as a real "tradeoff" or something.
    logic  rd_used, ra_used, rb_used, rc_used, rd_is_rc, rb_is_rd;
    always_comb begin : REG_MUX
        //reset them every time, just in case
        rd_used    = 1'b0;
        ra_used    = 1'b0;
        rb_used    = 1'b0;
        rc_used    = 1'b0;
        rd_is_rc   = 1'b0;
        rb_is_rd   = 1'b0;
        FMA_instr  = 1'b0;
        IFMA_instr = 1'b0;
        XMU_instr  = 1'b0;
        MEM_instr  = 1'b0;
        GUCH_instr = 1'b0;
        unique case (MM_instr[31:29])
            3'b000: begin //FMA
                {rd_used, ra_used, rb_used, rc_used} = 4'b1111;
                FMA_instr = 1'b1;
            end
            3'b001: begin //IFMA
                {rd_is_rc, ra_used, rb_used, rc_used} = 4'b1111;
                IFMA_instr = 1'b1;
            end
            3'b010: begin //XMU
                {rd_used, ra_used} = 2'b11;
                rb_used   = (instr[4:1] == 4'b1000) | (instr[4:1] == 4'b1001) | (instr[4:1] == 4'b1111);
                rc_used   = instr[4:1] == 4'b1111;
                XMU_instr = 1'b1;
            end
            3'b011: begin //MEM
                ra_used   = 1'b1;
                rd_used   = instr[2:0] == 3'b000;
                rb_is_rd  = instr[2:0] == 3'b001;
                MEM_instr = 1'b1;
            end
            3'b100: begin //GUCH
                GUCH_instr = 1'b1;
                unique case (instr[4:2])
                    //i love sv for that, and overall too
                    3'b000:         {ra_used, rb_used, rc_used} = 3'b111;
                    3'b001, 3'b011: {rd_used, ra_used, rb_used, rc_used} = 4'b1111;
                    3'b010:         {rd_used, ra_used, rb_used} = 3'b111;
                    3'b100: begin
                        ra_used = 1'b1;
                        rd_used = ~ALU_cmp;
                        rb_used = ALU_rb;
                    end
                    default: ;
                endcase
            end
            default: ;
        endcase
    end : REG_MUX

    //6'd63 means discard. And yeah thats pretty clean if you ask me
    assign instr_rd = rd_is_rc ? instr[10:5]  : rd_used ? instr[28:23] : 6'd63;
    assign instr_ra = ra_used  ? instr[22:17] : 6'd63;
    assign instr_rb = rb_is_rd ? instr[28:23] : rb_used ? instr[16:11] : 6'd63;
    assign instr_rc = rc_used  ? instr[10:5]  : 6'd63;

    //4 unifroms are stored in the LUTRAM
    (* ram_style = "distributed" *) logic [31:0] UNIF [57:60];

    //Simple round-robin fetching for now, gotta love randomely placed operands in the ISA
    //Also this is kinda expensive, but im afraid there is no way around it.
    logic  [4:0] PACK_cnt;
    assign PACKs_blk[PACK_cnt][0] =(
         (PACKs_rds [PACK_cnt][0] == instr_rd)
        |(PACKs_rds [PACK_cnt][0] == instr_ra)
        |(PACKs_rds [PACK_cnt][0] == instr_rb)
        |(PACKs_rds [PACK_cnt][0] == instr_rc)
    );
    assign PACKs_blk[PACK_cnt][1] =(
         (PACKs_rds [PACK_cnt][1] == instr_rd)
        |(PACKs_rds [PACK_cnt][1] == instr_ra)
        |(PACKs_rds [PACK_cnt][1] == instr_rb)
        |(PACKs_rds [PACK_cnt][1] == instr_rc)
    );
    logic  [2:0] coll;
    assign coll = {
        (instr_ra[5:4] == instr_rb[5:4]) & ~&instr_ra[5:4],
        (instr_ra[5:4] == instr_rc[5:4]) & ~&instr_ra[5:4],
        (instr_rb[5:4] == instr_rc[5:4]) & ~&instr_rb[5:4]
    };
    logic [4:0] PACK_nxt;
    always_ff @(posedge clk or negedge rst_n) begin : FETCHER
        if (!rst_n) begin //long time no see rst...
            PACK_cnt <= 5'h0;
        end else begin
            PACK_nxt <= PACK_cnt + 5'h1;
            if (instr_new) begin
                //fetch next one
                PACK_cnt <= PACK_nxt;
                PC <= PACKs_PCs[PACK_nxt];
                PACK_PC <= PACK_nxt;
                if (PACKs_sts[PACK_cnt] == FETCH) begin //needs fetch state
                    PACKs_instrs[PACK_cnt] <= MM_instr;
                    //this is for a waiting instruction
                    PACKs_waitrd[PACK_cnt] <= instr_rd;
                    PACKs_waitra[PACK_cnt] <= instr_ra;
                    PACKs_waitrb[PACK_cnt] <= instr_rb;
                    PACKs_waitrc[PACK_cnt] <= instr_rc;
                    PACKs_conf  [PACK_cnt] <= {&coll, |coll & ~&coll};

                    //Only slot 63 discards, ~&[5:4] trick doesn't work bc of uniforms.
                    needs_slot[PACK_cnt] <= ~&instr_rd;
                    new_instr <= 1'b0; //this is a prototype, alright?
                end
            end
        end
    end : FETCHER

    //I original had GTO planned, with with 2instruction deep buffer its
    //essentially useless, so plain oldest first is fine. The age matrix is
    //kinda cool, for each PACK store whether every other PACK is older or
    //newer using only 1 bit. Additionally second half is ~[j][i] so it
    //doesn't need full [31:0][31:0];
    logic [5:0] isscomb;
    logic age_matrix [0:31][0:31];
    logic [31:0] winner; //only one bit can be true
    logic [31:0] ready_mtrx;
    logic any, issued;
    always_comb begin : PICKER
        isscomb = 6'b111111; //not found
        issued  = 1'b0;
        for (int k = 0; k < 32; k++) begin //check is PACK is ready for each PACK
            ready_mtrx[k] = ~|(PACKs_blk[k] & PACKs_used[k]) & PACKs_sts[k] == INSTR & (~needs_slot[k] | ~&PACKs_used[k]) & ~|ISS_hold;
        end
        for (int i = 0; i < 32; i++) begin
            any = 1'b1;
            if (ready_mtrx[i]) begin
                for (int j = 0; j < 32; j++) begin
                    if (ready_mtrx[j] & (j != i)) begin
                        any = any & ((i > j) ? age_matrix[i][j] : ~age_matrix[j][i]);
                    end
                end
            end
            winner[i] = ready_mtrx[i] & any;
        end
        for (int i = 0; i < 32; i++) begin
            if (winner[i]) begin
                issued = 1'b1;
                isscomb = 6'(i); //love the tricks
            end
        end
    end : PICKER

    //if first slot is used, second one gotta be unused.
    //If first is unused, then we're good.
    logic  free;
    assign free = PACKs_used[isscomb][0];
    always_ff @(posedge clk) begin : ISSUER
        if (issued) begin
            PACKs_PCs [isscomb]       <= PACKs_PCs[isscomb] + 23'h1; //inc by 32 bits, 4byte addressible
            PACKs_msks[isscomb]       <= 12'hFFF; //all active for now
            PACKs_sts [isscomb]       <= FETCH;
            if (needs_slot[isscomb]) begin
                PACKs_used[isscomb][free] <= needs_slot[isscomb]; //nice comeback
                PACKs_rds [isscomb][free] <= PACKs_waitrd[isscomb];
                PACKs_blk [isscomb][free] <= 1'b0; //if issued its good
            end
        end
    end : ISSUER

    logic [4:0] PACK_ISS; //shout out big Nil
    logic [5:0] ISS_a, ISS_b, ISS_c;
    always_ff @(posedge clk) begin : ISS_CRRY
        if (issued) begin
            PACK_ISS <= isscomb[4:0];
            ISS_a    <= PACKs_waitra[isscomb];
            ISS_b    <= PACKs_waitrb[isscomb];
            ISS_c    <= PACKs_waitrc[isscomb];
        end
    end : ISS_CRRY

    logic [1:0] ISS_a_bank, ISS_b_bank, ISS_c_bank;
    logic       vanquished_a, vanquished_b, vanquished_c;
    always_ff @(posedge clk or negedge rst_n) begin : VANQ_ST
        if (!rst_n) begin
            ISS_a_bank <= 2'b11;
            ISS_b_bank <= 2'b11;
            ISS_c_bank <= 2'b11;
            ISS_hold   <= 2'd0;
        end else if (issued) begin
            ISS_a_bank <= PACKs_waitra[isscomb][5:4];
            ISS_b_bank <= PACKs_waitrb[isscomb][5:4];
            ISS_c_bank <= PACKs_waitrc[isscomb][5:4];
            ISS_hold   <= PACKs_conf[isscomb];
        end else begin
            //I might be a little crazy
            ISS_a_bank <= 2'b11;
            ISS_b_bank <= vanquished_b ? 2'b11 : ISS_b_bank;
            ISS_c_bank <= vanquished_c ? 2'b11 : ISS_c_bank;
            ISS_hold   <= |ISS_hold ? ISS_hold - 2'd1 : 2'd0;
        end
    end : VANQ_ST

    //Two BRAM36s in True dual port mode give two independent 72bit reads
    //per cycle, therefore allowing 2 XMU-Ts per SAM.
    (* ram_style = "block" *) logic [71:0] TBL [0:1023];
    initial begin
        $readmemh("transcendentals.mem", TBL);
    end
    logic [71:0] TBL_data0, TBL_data1;
    always_ff @(posedge clk) begin
        TBL_data0 <= TBL[rom_addr0];
        TBL_data1 <= TBL[rom_addr1];
    end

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
    assign vanquished_a = ~&ISS_a_bank;
    assign vanquished_b = ~&ISS_b_bank & (ISS_b_bank != ISS_a_bank);
    assign vanquished_c = ~&ISS_c_bank & (ISS_c_bank != ISS_a_bank) & (ISS_c_bank != ISS_b_bank);

    always_comb begin : VANQ
        for (int i = 0; i < 3; i++) begin
            if begin
                (vanquished_b & (ISS_b_bank == 2'(i))) RF_raddr[i] = {PACK_ISS, ISS_b[3:0]};
            end else if begin
                (vanquished_c & (ISS_c_bank == 2'(i))) RF_raddr[i] = {PACK_ISS, ISS_c[3:0]};
            end else begin
                RF_raddr[i] = {PACK_ISS, ISS_a[3:0]};
            end
        end
    end : VANQ

endmodule
