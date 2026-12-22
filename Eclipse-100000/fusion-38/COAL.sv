module COAL (
    //COAL - Combines Overlapping Addresses of Lanes aka Coalescer
    //Coalescer that takes addresses from 12 lanes and produces row numberf
    //from them, the pipeline looks like that
    //               [- DC
    //SAM -> COAL -> [- ARNA
    //               [- UC/PCIe (more on UC later)
    //Also i really love coal, i remember buying 40kg bag of coke, which also
    //a funny story, i saw a thumbnail of someone making coke forge and i was
    //like holy shit. Then i watched a video and there was no coke there, only
    //coal lmao. Anyways i bought those 40kg of coke and i was fueling my
    //forge with it and dude it was a disaster, first of all it needed like
    //1000C to start burning so i had to use regular charcoal too, and second
    //it was like fully contaminated with sulfur and other nasty stuff, it
    //smelled horrible and it was horrible to breath it so i tried not to do it.
    //Anyways inputs
    input logic clk,
    input logic rst_n,

    //remember that store/loads are ra + imm14, imma add them here
    input logic [31:0] ras [0:15],
    input logic [13:0] imm14,
    input logic [15:0] mem_msk,
    //So first of all DC is read-only bc of coherence, if SAM writes something
    //to memory and other SAM accesses the same memory its gonna be bad, and
    //it isn't a huge deal bc of arna. Second, UC can load and store.
    //Third final pixels are written straight to the PCIe
    //{load/store, op}
    //if mem_op[2] //load
    //  00: ARNA stack
    //  01: ARNA heap
    //  10: UC
    //  11: DC
    //else //store
    //  00: ARNA stack
    //  01: ARNA heap
    //  10: UC
    //  11: PCIe
    input logic [2:0]  mem_op,
    input logic [31:0] mem_data [0:15], //for stores

    input logic [4:0]  mem_PACK,
    input logic [5:0]  mem_rd,
    input logic [1:0]  mem_slot, //thats for dep shenanigans, btw i might expand dep to 4 later
    input logic [0:0]  new_mem,

    //to SAM
    output logic [15:0] served, //whether served to line or not yet
    output logic Q_Q_full,

    //from whatever
    input logic COAL_awck,

    //to whatever
    output logic [25:0] cyc_line,    //outputs one line per cycle
    output logic [0:0]  COAL_vld,
    output logic [15:0] COAL_lmsk, //lane mask
    output logic [31:0] COAL_data   [0:15], //through Q too
    output logic [15:0] COAL_we,
    output logic [3:0]  COAL_addrlo [0:15],
    output logic [0:0]  COAL_last, //GEN_done sequential
    output logic [2:0]  COAL_op,  //through Q
    output logic [4:0]  COAL_PACK,
    output logic [5:0]  COAL_rd,
    output logic [1:0]  COAL_slot
);

    //=> ADDR (Adder of Addresses) <=//
    //peak name honestly
    logic [15:0][31:0] ADDR_addr;
    always_ff @(posedge clk) begin : ADDR
        if (new_mem) begin
            for (int a = 0; a < 16; a++) begin
                ADDR_addr[a] <= ras[a] + {{18{imm14[13]}}, imm14};
            end
        end
    end : ADDR

    logic ADDR_new;
    logic [15:0] ADDR_msk;
    logic [15:0] ADDR_tag;
    logic [15:0][31:0] ADDR_data;
    always_ff @(posedge clk) begin : ADDR_CRRY
        ADDR_new <= new_mem;
        ADDR_msk <= mem_msk;
        ADDR_tag <= {mem_op, mem_PACK, mem_rd, mem_slot};
        for (int i = 0; i < 16; i++) begin
            ADDR_data[i] <= mem_data[i];
        end
    end : ADDR_CRRY

    //=> Q (Queue) <=//
    //FIFO for reqs, since they can be issued faster than coal can handle them.
    //I chose depth 32 bc its simply minimum LUTRAM depth and it should be
    //plenty, maybe even overkill, but hey ill take it.
    //Dude like why the hell does vivado treat ram_style as a suggestion?
    //It must be a hard error, i excplicetly wrote ram_style = "distributed"
    //And vivado just sends me one warning i lost in 100nds of others.
    //Wait there is a way to make it a hard error, nice
    (* ram_style = "distributed" *) logic [511:0] Q_Q    [0:31]; //lowkey aura var name
    (* ram_style = "distributed" *) logic [15:0]  Q_msk  [0:31];
    (* ram_style = "distributed" *) logic [15:0]  Q_tag  [0:31];
    (* ram_style = "distributed" *) logic [511:0] Q_data [0:31];

    logic  GEN_done, Q_emp, Q_pop;
    logic  [5:0] Q_hQ, Q_tQ; //head and tail
    logic  GEN_take, GEN_vld;
    logic  SCAGA0_take, SCAGA0_vld, SCAGA1_take;
    logic  CMP_vld, CMP_pop;
    logic  [15:0][31:0] Q_head;
    assign Q_head = Q_Q[Q_tQ[4:0]];

    always_comb begin : Q_Q_Q
        Q_emp       = Q_hQ == Q_tQ;
        SCAGA1_take = ~COAL_vld   | COAL_awck;
        SCAGA0_take = ~SCAGA0_vld | SCAGA1_take;
        GEN_take    = ~GEN_vld    | SCAGA0_take;
        CMP_pop     = CMP_vld & GEN_done & GEN_take;
        Q_pop       = ~Q_emp & (~CMP_vld | CMP_pop);
    end : Q_Q_Q

    always_ff @(posedge clk) begin : Q_WR
        if (ADDR_new) begin
            Q_Q  [Q_hQ[4:0]]  <= ADDR_addr;
            Q_msk[Q_hQ[4:0]]  <= ADDR_msk;
            Q_tag[Q_hQ[4:0]]  <= ADDR_tag;
            Q_data[Q_hQ[4:0]] <= ADDR_data;
        end
    end : Q_WR

    always_ff @(posedge clk or negedge rst_n) begin : Q_PTR
        if (!rst_n) begin
            Q_hQ     <= 6'h0;
            Q_tQ     <= 6'h0;
            Q_Q_full <= 1'b0;
        end else begin
            Q_Q_full <= (Q_hQ - Q_tQ) >= 6'd22; //that always looks so weird
            if (ADDR_new) begin
                Q_hQ <= Q_hQ + 6'h1;
            end
            if (Q_pop) begin
                Q_tQ <= Q_tQ + 6'h1;
            end
        end
    end : Q_PTR

    //=> CMP (Compare) <=//
    //Compare all the addresses to potentially merge them
    //Also this is as symmetrical as age matrix is so i need to do only 66
    //comparisons instead of 144, ill still have 144 ffs bc why not
    logic [15:0][15:0] same; //1 if lane's i line is equal to lane's j line
    always_ff @(posedge clk) begin : CMP
        if (Q_pop) begin //i don't think it fits
            for (int i = 0; i < 16; i++) begin
                same[i][i] <= 1'b1;
                for (int j = i + 1; j < 16; j++) begin
                    same[i][j] <= (Q_head[i][29:4] == Q_head[j][29:4]);
                    same[j][i] <= (Q_head[i][29:4] == Q_head[j][29:4]);
                end
            end
        end
    end : CMP

    logic [15:0][31:0] CMP_addr, CMP_data;
    logic [15:0] CMP_tag;
    logic [15:0] CMP_msk;
    always_ff @(posedge clk) begin : CMP_CRRY
        if (Q_pop) begin
            CMP_addr <= Q_head; //does this work?
            CMP_data <= Q_data[Q_tQ[4:0]];
            CMP_tag  <= Q_tag [Q_tQ[4:0]];
            CMP_msk  <= Q_msk [Q_tQ[4:0]];
        end
    end : CMP_CRRY

    always_ff @(posedge clk or negedge rst_n) begin : CMP_RST
        if (!rst_n) begin
            CMP_vld <= 1'b0;
        end else if (Q_pop) begin
            CMP_vld <= 1'b1;
        end else if (CMP_pop) begin
            CMP_vld <= 1'b0;
        end
    end : CMP_RST

    //=> LEAD (Leaders) <=//
    //Find leaders in that cycle and use them in the next one, as i assumed it
    //doesn't fit into the same cycle. Next time i gotta test actually,
    //actually why didn't i test it now this time?
    //And yeah this is the same hot pick i use like everywhere
    //ldrs is 1 for all lanes that still needs to be issued, i mean not issued
    //but ykwim
    logic [15:0] ldrs;
    logic [0:0]  one_line;
    always_comb begin : FIND_LDRS
        ldrs     = CMP_msk;
        one_line = 1'b1;
        for (int i = 0; i < 16; i++) begin
            for (int j = 0; j < i; j++) begin
                ldrs[i]  = ldrs[i]  & ~(CMP_msk[j] & same[j][i]);
                one_line = one_line & ~(CMP_msk[i] & CMP_msk[j] & ~same[j][i]);
            end
        end
    end : FIND_LDRS

    logic [15:0] LEAD_ldrs, pick;
    always_ff @(posedge clk or negedge rst_n) begin : LEAD_LDR
        if (!rst_n) begin
            LEAD_ldrs <= 16'h0;
            GEN_done  <= 1'b1;
        end else if (CMP_pop) begin
            LEAD_ldrs <= ldrs;
            GEN_done  <= one_line;
        end else if (GEN_take) begin
            LEAD_ldrs <= LEAD_ldrs & ~pick;
            //Well i glad i did popcount manually in xmum, or maybe not
            //I didn't even know sv had such a macros, and popcount too, that
            //nice ig.
            GEN_done  <= $countones(LEAD_ldrs) <= 2;
        end
    end : LEAD_LDR

    logic [0:0] LEAD_vld;
    always_ff @(posedge clk or negedge rst_n) begin : LEAD_RST
        if (!rst_n) begin
            LEAD_vld <= 1'b0;
        end else if (CMP_pop) begin
            LEAD_vld <= 1'b1;
        end else if (GEN_done & GEN_take) begin
            LEAD_vld <= 1'b0;
        end
    end : LEAD_RST

    logic [15:0][15:0] LEAD_same;
    logic [15:0][31:0] LEAD_addr, LEAD_data;
    logic [15:0] LEAD_tag;
    always_ff @(posedge clk) begin : LEAD_CRRY
        if (CMP_pop) begin
            LEAD_same <= same;
            LEAD_addr <= CMP_addr;
            LEAD_data <= CMP_data;
            LEAD_tag  <= CMP_tag;
        end
    end : LEAD_CRRY

    //=> GEN (Generate) <=//
    //Generate the final lines.
    //And pick actualy picks the lanes to generate
    logic [15:0] waiting, merged;
    logic [25:0] pick_line;
    always_comb begin : PICK_LANE
        waiting   = ~served;
        pick      = LEAD_ldrs & (~LEAD_ldrs + 16'h1);
        merged    = 16'h0;
        pick_line = 26'h0;
        for (int i = 0; i < 16; i++) begin
            merged    = merged    | (LEAD_same[i] & {16{pick[i]}});
            pick_line = pick_line | (LEAD_addr[i][29:4] & {26{pick[i]}});
        end
    end : PICK_LANE

    logic [25:0] GEN_line;
    always_ff @(posedge clk or negedge rst_n) begin : GEN
        if (!rst_n) begin
            served <= 16'hFFFF;
        end else begin
            if (GEN_take & |waiting) begin
                GEN_line <= pick_line;
            end
            if (CMP_pop) begin
                served <= ~CMP_msk; //thats really nice
            end else if (GEN_take) begin
                served <= served | merged;
            end
        end
    end : GEN

    always_ff @(posedge clk or negedge rst_n) begin : GEN_VALID
        if (!rst_n) begin
            GEN_vld <= 1'b0;
        end else if (GEN_take) begin
            GEN_vld <= LEAD_vld;
        end
    end : GEN_VALID

    logic [15:0] GEN_lmsk;
    logic [0:0]  GEN_last;
    logic [2:0]  GEN_op;
    logic [4:0]  GEN_PACK;
    logic [5:0]  GEN_rd;
    logic [1:0]  GEN_slot;
    logic [3:0]  GEN_addrlo [0:15];
    logic [31:0] GEN_data   [0:15];
    //Technically CRRY is valid here since it CRRYs it to the next module
    always_ff @(posedge clk) begin : GEN_CRRY
        if (GEN_take) begin
            GEN_lmsk <= merged & waiting;
            GEN_last <= GEN_done;
            {GEN_op, GEN_PACK, GEN_rd, GEN_slot} <= LEAD_tag;
            for (int i = 0; i < 16; i++) begin
                GEN_addrlo[i] <= LEAD_addr[i][3:0];
                GEN_data  [i] <= LEAD_data[i];
            end
        end
    end : GEN_CRRY

    //=> SCAGA0 (Scatter or Gather) <=//
    //Here i thought COAL was done, but i forgot abotu scatter and gather
    //So essentially memory is, lets be real, pretty chaotic. And oftentimes
    //i'd say usually lane does want its corresponding word, since address is
    //ra + imm14 higher lane can request lower memory, like thats just what it
    //is, and for loads its fine but for store it isn't, i gotta reshuffle
    //them so every address is on own lane i can't fucking speak right now
    //just forget and read the code.
    //in the COAL i only scatter, and idk why stage is called SCAGA, actually
    //i do know - i like that name.
    logic [3:0]  SCAGA0_src [0:15];
    logic [15:0] SCAGA0_we;
    always_ff @(posedge clk) begin : SCAGA0
        if (SCAGA0_take) begin
            SCAGA0_we <= 16'h0;
            for (int i = 15; i >= 0; i--) begin
                if (~GEN_op[2]) begin
                    if (GEN_lmsk[i]) begin
                        SCAGA0_src[~|GEN_op[1:0] ? 4'(i) : GEN_addrlo[i]] <= 4'(i);
                        SCAGA0_we [~|GEN_op[1:0] ? 4'(i) : GEN_addrlo[i]] <= 1'b1;
                    end
                end else begin //gather happens on load somewhere prolly
                    SCAGA0_src[i] <= 4'(i); //just CRRY
                end
            end
        end
    end : SCAGA0

    always_ff @(posedge clk or negedge rst_n) begin : SCAGA0_VLD
        if (!rst_n) begin
            SCAGA0_vld <= 1'b0;
        end else if (SCAGA0_take) begin
            SCAGA0_vld <= GEN_vld;
        end
    end : SCAGA0_VLD

    //CRRY everything else
    logic [25:0] SCAGA0_line;
    logic [15:0] SCAGA0_lmsk;
    logic [0:0]  SCAGA0_last;
    logic [15:0] SCAGA0_tag;
    logic [3:0]  SCAGA0_addrlo [0:15];
    logic [31:0] SCAGA0_data   [0:15];
    always_ff @(posedge clk) begin : SCAGA0_CRRY
        if (SCAGA0_take) begin
            SCAGA0_line <= GEN_line;
            SCAGA0_lmsk <= GEN_lmsk;
            SCAGA0_last <= GEN_last;
            SCAGA0_tag  <= {GEN_op, GEN_PACK, GEN_rd, GEN_slot};
            for (int i = 0; i < 16; i++) begin
                SCAGA0_addrlo[i] <= GEN_addrlo[i];
                SCAGA0_data  [i] <= GEN_data[i];
            end
        end
    end : SCAGA0_CRRY

    //=> SCAGA1 (Scatter and not Gather 1) <=//
    //Yup spilling it in two, as usual, bc it doesn't fit and it was 11K luts
    //dude thats outregious, hopefully it helps
    always_ff @(posedge clk) begin : SCAGA1
        if (SCAGA1_take) begin
            COAL_we <= SCAGA0_we;
            for (int i = 0; i < 16; i++) begin
                COAL_data[i] <= SCAGA0_data[SCAGA0_src[i]];
            end
        end
    end : SCAGA1

    always_ff @(posedge clk or negedge rst_n) begin : SCAGA1_VLD
        if (!rst_n) begin
            COAL_vld <= 1'b0;
        end else if (SCAGA1_take) begin
            COAL_vld <= SCAGA0_vld;
        end
    end : SCAGA1_VLD

    always_ff @(posedge clk) begin : SCAGA1_CRRY
        if (SCAGA1_take) begin
            cyc_line  <= SCAGA0_line;
            COAL_lmsk <= SCAGA0_lmsk;
            COAL_last <= SCAGA0_last;
            {COAL_op, COAL_PACK, COAL_rd, COAL_slot} <= SCAGA0_tag;
            for (int i = 0; i < 16; i++) begin
                COAL_addrlo[i] <= SCAGA0_addrlo[i];
            end
        end
    end : SCAGA1_CRRY

endmodule
