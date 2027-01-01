module COAL (
    //COAL - Combines Overlapping Addresses of Lanes aka Coalescer
    //COAL utilizes 4182 LUTs and 4309ffs, ans meets 2.5 target by
    //implementing 11 pipeline stages on a good day.
    //With DC and ARNA added though it utilizes:
    //4814LUTs, 32BRAM18s and 4664ffs as well as succesefully meets 2.5ns
    //target with exactly 0.000ns slack. (I ran it with 2.225ns target tho and
    //slack was -0.212ns, so its slightly better than that)
    //
    //Also dude ik that coal has too much commentary already but can i just
    //say how nicely fusion comes together, i love it so much already
    //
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
    input logic [12:0] imm13,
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
    input logic [33:0] mem_data [0:15], //for stores

    input logic [4:0]  mem_PACK,
    input logic [5:0]  mem_rd,
    input logic [1:0]  mem_slot, //thats for dep shenanigans, btw i might expand dep to 4 later
    input logic [0:0]  new_mem,
    input logic [1:0]  mem_size,

    //to SAM
    output logic Q_Q_full,
    output logic bad_stack, bad_heap,

    //from whatever UC
    input logic UC_rdy,

    //to whatever
    output logic [25:0] cyc_line,    //outputs one line per cycle
    output logic [0:0]  COAL_vld,
    output logic [15:0] COAL_lmsk, //lane mask
    output logic [15:0] COAL_we,
    output logic [33:0] COAL_data   [0:15], //through Q too
    output logic [3:0]  COAL_addrlo [0:15],
    output logic [0:0]  COAL_last, //GEN_done sequential
    output logic [2:0]  COAL_op,  //through Q
    output logic [4:0]  COAL_PACK,
    output logic [5:0]  COAL_rd,
    output logic [1:0]  COAL_slot,
    output logic [1:0]  COAL_memsz,

    //to guess what
    input logic [0:0]  ARNA_awck,
    input logic [4:0]  ARNA_size,
    input logic [33:0] ARNA_rdata [0:15],

    //from something maybe, hopefully
    output logic [25:0] SCAGA0_line,
    output logic coal_scaga1_isDC,
    output logic [1:0]  SCAGA1_beat,
    output logic beat_more,
    input  logic DC_awck, dc_scaga1_awck,
    input  logic DC_miss,

    input logic SCAGA1_rply, dc_scaga1_rply,
    input logic [4:0]  SCAGA1_slot,
    input logic [4:0]  RPLY_slot,
    input logic [4:0]  DC_ms, //miss slot
    input logic [31:0] DC_out [0:15],

    //final outputs to the SAM
    output logic [0:0]  GA_vld,
    output logic [15:0] GA_lmsk,
    output logic [33:0] GA_data [0:15],
    output logic [0:0]  GA_last,
    output logic [5:0]  GA_row,
    output logic [4:0]  GA_PACK,
    output logic [5:0]  GA_rd,
    output logic [1:0]  GA_slot,

    output logic [4:0]  DLY2_PACK,
    output logic [1:0]  DLY2_slot
);

    //=> ADDR (Adder of Addresses) <=//
    //peak name honestly
    logic [15:0][31:0] ADDR_addr;
    always_ff @(posedge clk) begin : ADDR
        if (new_mem) begin
            for (int a = 0; a < 16; a++) begin
                ADDR_addr[a] <= ras[a] + {{19{imm13[12]}}, imm13};
            end
        end
    end : ADDR

    logic ADDR_new;
    logic [15:0] ADDR_msk;
    logic [17:0] ADDR_tag;
    logic [15:0][33:0] ADDR_data;
    always_ff @(posedge clk) begin : ADDR_CRRY
        ADDR_new <= new_mem;
        ADDR_msk <= mem_msk;
        ADDR_tag <= {mem_size, mem_op, mem_PACK, mem_rd, mem_slot};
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
    (* ram_style = "distributed" *) logic [415:0] Q_Q      [0:31]; //lowkey aura var name
    (* ram_style = "distributed" *) logic [63:0]  Q_Q_lo   [0:31];
    (* ram_style = "distributed" *) logic [15:0]  Q_Q_msk  [0:31];
    (* ram_style = "distributed" *) logic [17:0]  Q_Q_tag  [0:31];
    (* ram_style = "distributed" *) logic [543:0] Q_Q_data [0:31];
    (* ram_style = "distributed" *) logic [23:0]  Q_Q_bump [0:31];
    (* ram_style = "distributed" *) logic [3:0]   Q_Q_ldr  [0:31];

    logic  Q_emp, Q_pop, Q_free;
    logic  [5:0]  Q_hQ, Q_tQ, Q_fQ; //head and tail
    logic  [31:0] Q_done;

    always_comb begin : Q_Q_Q
        Q_emp  = Q_hQ == Q_tQ;
        Q_pop  = CMP1_take & ~Q_emp & ~CMP1_again & ~PICK_clash & ~CMP0_clash;
        Q_free = Q_done[Q_fQ[4:0]];
    end : Q_Q_Q

    logic [15:0][25:0] addr_hi;
    logic [15:0][3:0]  addr_lo;
    always_comb begin : ADDR_SPLIT
        for (int i = 0; i < 16; i++) begin
            addr_hi[i] = ADDR_addr[i][29:4];
            addr_lo[i] = ADDR_addr[i][3:0];
        end
    end : ADDR_SPLIT

    //Trust me this sames luts
    //Basically bumber checks whether addresses would collide with each other,
    //but its a little more complicated, more on that later
    logic [3:0][5:0] addr_bump;
    always_comb begin : BUMPER
        for (int i = 0; i < 4; i++) begin
            for (int j = 1; j < 4; j++) begin
                for (int k = 0; k < j; k++) begin
                    addr_bump[i][(j * (j-1)) / 2 + k] = (ADDR_addr[{2'(j), 2'(i)}][7:2] == ADDR_addr[{2'(k), 2'(i)}][7:2])
                                                            & (ADDR_addr[{2'(j), 2'(i)}][1:0] != ADDR_addr[{2'(k), 2'(i)}][1:0]);
                end
            end
        end
    end : BUMPER

    //So i now store the winner as a simple address rather then a hot vector
    //I do it by first finding in what group is it (0-4) and then finding
    //within lowest group where it exists. And stores it in the Q_Q_ldr
    //LDR is leader btw not load
    logic [2:0]      addr_any;
    logic [3:0][1:0] addr_fst;
    logic [3:0]      addr_ldr;
    always_comb begin : ADDR_LDR
        for (int i = 0; i < 4; i++) begin
            addr_fst[i] = ADDR_msk[4*i] ? 2'd0 : ADDR_msk[4*i+1] ? 2'd1 : ADDR_msk[4*i+2] ? 2'd2 : 2'd3;
        end
        addr_any      = {|ADDR_msk[11:8], |ADDR_msk[7:4], |ADDR_msk[3:0]};
        addr_ldr[3:2] = addr_any[0] ? 2'd0 : addr_any[1] ? 2'd1 : addr_any[2] ? 2'd2 : 2'd3; //lowest bit, as usual
        addr_ldr[1:0] = addr_fst[addr_ldr[3:2]];
    end : ADDR_LDR

    always_ff @(posedge clk) begin : Q_WR
        if (ADDR_new) begin
            Q_Q     [Q_hQ[4:0]] <= addr_hi;
            Q_Q_lo  [Q_hQ[4:0]] <= addr_lo;
            Q_Q_msk [Q_hQ[4:0]] <= ADDR_msk;
            Q_Q_tag [Q_hQ[4:0]] <= ADDR_tag;
            Q_Q_data[Q_hQ[4:0]] <= ADDR_data;
            Q_Q_bump[Q_hQ[4:0]] <= addr_bump;
            Q_Q_ldr [Q_hQ[4:0]] <= addr_ldr;
        end
    end : Q_WR

    always_ff @(posedge clk or negedge rst_n) begin : Q_PTR
        if (!rst_n) begin
            Q_hQ     <= 6'h0;
            Q_tQ     <= 6'h0;
            Q_fQ     <= 6'h0;
            Q_done   <= 32'h0;
            Q_Q_full <= 1'b0;
        end else begin
            Q_Q_full <= (Q_hQ - Q_fQ) >= 6'd22; //that always looks so weird
            if (ADDR_new) begin
                Q_hQ <= Q_hQ + 6'h1;
            end
            if (Q_pop) begin
                Q_tQ <= Q_tQ + 6'h1;
            end
            if (Q_free) begin
                Q_fQ              <= Q_fQ + 6'h1;
                Q_done[Q_fQ[4:0]] <= 1'b0;
            end
            if (SCAGA0_vld & SCAGA0_last & SCAGA0_take) begin
                Q_done[SCAGA0_idx] <= 1'b1;
            end
        end
    end : Q_PTR

    //=> PICK (Pick the Leader) <=//
    //So previosly this was CMP stage (its right below rn but whatever)
    //however i realized that i was dumb asf, i compared every lane to every
    //other but i used result only for leader's same lanes, which can be done
    //in 16 cmps instead of 58 or whatever i was doing. This requires a minor
    //rewrite but im good with that.
    //As for PICK stage it picks
    logic [15:0] left; //right
    logic [17:0] tag;
    logic [5:0]  head_tag;
    logic [4:0]  idx;
    logic [5:0]  row;
    always_comb begin : PICK_LANE
        idx  = CMP1_again ? CMP1_idx  : Q_tQ[4:0]; //if not finished yet, continue, if finished - fetch new instr
        left = CMP1_again ? CMP1_left : Q_Q_msk[Q_tQ[4:0]]; //and new mask
        tag  = Q_Q_tag[idx];
        head_tag = {Q_Q_tag[Q_tQ[4:0]][15], Q_Q_tag[Q_tQ[4:0]][12:8]};
        //so for a 4x load row stays the same for 4 cycles and only addrlo
        //changes. Same for 3x and 2x lo and hi but for 3 and 2 cycles isntead
        row  = CMP1_again ? CMP1_row + {4'h0, CMP1_memsz} + 6'h1 : {4'h0, tag[17:16]};
    end : PICK_LANE

    //Find the same one for CMP1_left
    logic [2:0]      pick_any;
    logic [3:0][1:0] pick_fst;
    logic [1:0]      pick_grp;
    logic [3:0]      pick_ldr;
    always_comb begin : AGAIN_LDR
        for (int i = 0; i < 4; i++) begin
            pick_fst[i] = CMP1_left[4*i] ? 2'd0 : CMP1_left[4*i+1] ? 2'd1 : CMP1_left[4*i+2] ? 2'd2 : 2'd3;
        end
        pick_any = {|CMP1_left[11:8], |CMP1_left[7:4], |CMP1_left[3:0]};
        pick_grp = pick_any[0] ? 2'd0 : pick_any[1] ? 2'd1 : pick_any[2] ? 2'd2 : 2'd3;
        pick_ldr = CMP1_again ? {pick_grp, pick_fst[pick_grp]} : Q_Q_ldr[Q_tQ[4:0]];
    end : AGAIN_LDR

    logic [15:0][25:0] PICK_lines;
    logic [15:0] PICK_left;
    logic [3:0]  PICK_ldr;
    logic [17:0] PICK_tag;
    logic [4:0]  PICK_idx;
    logic [5:0]  PICK_row;
    always_ff @(posedge clk) begin : PICK_CRRY
        if (CMP1_take) begin
            PICK_lines <= Q_Q[idx];
            PICK_ldr   <= pick_ldr;
            PICK_left  <= left;
            PICK_tag   <= tag;
            PICK_idx   <= idx;
            PICK_row   <= row;
        end
    end : PICK_CRRY

    logic [0:0] PICK_vld;
    always_ff @(posedge clk or negedge rst_n) begin : PICK_RST
        if (!rst_n) begin
            PICK_vld <= 1'b0;
        end else if (CMP1_take) begin
            PICK_vld <= CMP1_again | Q_pop;
        end
    end : PICK_RST

    logic  PICK_clash;
    assign PICK_clash = PICK_vld & |PICK_tag[14:13] & (PICK_tag[12:8] == head_tag[4:0]) & ~(PICK_tag[15] & head_tag[5]);

    //=> CMP0 (Compare 0) <=//
    //Compare all addresses only to one leader address, and merges ones with
    //the same line. Thats much better than i had before
    logic [25:0] pick_line;
    assign pick_line = PICK_lines[PICK_ldr];

    //start CMP for a lower half, bc it just wouldn't fit as i discovered from
    //previos version
    logic [15:0][8:0] CMP0_same;
    always_ff @(posedge clk) begin : CMP0
        if (CMP1_take) begin
            for (int i = 0; i < 16; i++) begin
                for (int k = 0; k < 8; k++) begin
                    CMP0_same[i][k] <= (PICK_lines[i][3*k +: 3] == pick_line[3*k +: 3]);
                end
                CMP0_same[i][8] <= (PICK_lines[i][25:24] == pick_line[25:24]);
            end
        end
    end : CMP0

    logic [3:0][5:0] bump;
    logic [15:0] lane_ok;
    assign bump = Q_Q_bump[PICK_idx];
    always_comb begin : BUMPED
        lane_ok = 16'hFFFF;
        for (int i = 0; i < 4; i++) begin
            for (int j = 1; j < 4; j++) begin
                for (int k = 0; k < j; k++) begin
                    if (bump[i][(j*(j-1))/2 + k] & PICK_left[{2'(k), 2'(i)}]) begin
                        lane_ok[{2'(j), 2'(i)}] = 1'b0;
                    end
                end
            end
        end
    end : BUMPED

    logic [25:0] CMP0_line;
    logic [15:0] CMP0_left, CMP0_ok;
    logic [17:0] CMP0_tag;
    logic [4:0]  CMP0_idx;
    logic [5:0]  CMP0_row;
    always_ff @(posedge clk) begin : CMP0_CRRY
        if (CMP1_take) begin
            CMP0_line <= pick_line;
            CMP0_left <= PICK_left;
            CMP0_tag  <= PICK_tag;
            CMP0_idx  <= PICK_idx;
            CMP0_row  <= PICK_row;
            CMP0_ok   <= lane_ok | {16{~|PICK_tag[14:13]}};
        end
    end : CMP0_CRRY

    logic [0:0] CMP0_vld;
    always_ff @(posedge clk or negedge rst_n) begin : CMP0_RST
        if (!rst_n) begin
            CMP0_vld <= 1'b0;
        end else if (CMP1_take) begin
            CMP0_vld <= PICK_vld;
        end
    end : CMP0_RST

    logic  CMP0_clash;
    assign CMP0_clash = CMP0_vld & |CMP0_tag[14:13] & (CMP0_tag[12:8] == head_tag[4:0]) & ~(CMP0_tag[15] & head_tag[5]);

    //=> CMP1 (Compare 1) <=//
    //Finish the CMP, its just that easy
    logic [15:0] merged, left_aft;
    always_comb begin : MERGE
        for (int i = 0; i < 16; i++) begin
            merged  [i] = CMP0_left[i] &  &{CMP0_same[i], CMP0_ok[i]};
            left_aft[i] = CMP0_left[i] & ~&{CMP0_same[i], CMP0_ok[i]};
        end
    end : MERGE

    logic  CMP1_vld, CMP1_again, CMP1_take;
    assign CMP1_take = ~CMP1_vld | SCAGA0_take;
    always_ff @(posedge clk or negedge rst_n) begin : CMP1_RST
        if (!rst_n) begin
            CMP1_vld   <= 1'b0;
            CMP1_again <= 1'b0;
        end else if (CMP1_take) begin
            CMP1_vld   <= CMP0_vld;
            CMP1_again <= CMP0_vld & |left_aft;
        end
    end : CMP1_RST

    logic [25:0] CMP1_line;
    logic [15:0] CMP1_lmsk, CMP1_left;
    logic [0:0]  CMP1_last;
    logic [1:0]  CMP1_memsz;
    logic [2:0]  CMP1_op;
    logic [4:0]  CMP1_PACK;
    logic [5:0]  CMP1_rd;
    logic [1:0]  CMP1_slot;
    logic [4:0]  CMP1_idx;
    logic [5:0]  CMP1_row;
    logic [15:0][3:0] CMP1_addrlo, CMP1_word;
    always_ff @(posedge clk) begin : CMP1_CRRY
        if (CMP1_take) begin
            CMP1_line   <= CMP0_line;
            CMP1_idx    <= CMP0_idx;
            CMP1_row    <= CMP0_row;
            CMP1_addrlo <= Q_Q_lo[CMP0_idx];
            {CMP1_memsz, CMP1_op, CMP1_PACK, CMP1_rd, CMP1_slot} <= CMP0_tag;
            for (int i = 0; i < 16; i++) begin
                CMP1_word[i] <= ~|CMP0_tag[14:13] ? 4'(i) : Q_Q_lo[CMP0_idx][4*i +: 4];
            end
        end
        if (CMP1_take) begin
            CMP1_lmsk <= merged;
            CMP1_left <= left_aft;
            CMP1_last <= ~|left_aft;
        end
    end : CMP1_CRRY


    //=> SCAGA0 (Scatter or Gather) <=//
    //Here i thought COAL was done, but i forgot abotu scatter and gather
    //So essentially memory is, lets be real, pretty chaotic. And oftentimes
    //i'd say usually lane does want its corresponding word, since address is
    //ra + imm14 higher lane can request lower memory, like thats just what it
    //is, and for loads its fine but for store it isn't, i gotta reshuffle
    //them so every address is on own lane i can't fucking speak right now
    //just forget and read the code.

    //in the COAL i only scatter, and idk why stage is called SCAGA, actually
    //i do know - i like that name. Alright i was confused yesterday or
    //something, it was weird, now im realizing that loads do have the same
    //issue so glad i kept name SCAGA bc its actually valid now. And it
    //doesn't require any changes, it just changes interface for a near future

    //Okay so one more change, previosely i had just a plain rows of 16:1
    //muxes, with assumption that each lane is independent of each other and
    //can access any random word. That fortunately, usually is not the case,
    //hence i replaced it with 2 levels of 4:1 muxes, one chooses part other
    //chooses word within that part for every lane. That means that if any lanes
    //that are 4 appart request different words within the same 4 word group
    //it just wouldn't work. However it is as random as it sounds and usually
    //iy wouldn't happen. And even if it does, since COAL can just repeat
    //everything again, it just would and it only rarely costs latency. Saves
    //1024LUTs by the way, which im very happy about.
    logic [15:0][3:0] word_hit, mid_hit;
    always_comb begin : HITTER //that looks interesting...
        word_hit = 64'h0;
        for (int i = 0; i < 16; i++) begin
            for (int j = 0; j < 4; j++) begin
                for (int k = 0; k < 4; k++) begin
                    word_hit[i][j] = word_hit[i][j] | (CMP1_lmsk[{2'(k), 2'(j)}] & (CMP1_word[{2'(k), 2'(j)}] == 4'(i)));
                end
            end
        end
        for (int i = 0; i < 4; i++) begin
            for (int j = 0; j < 4; j++) begin
                for (int k = 0; k < 4; k++) begin
                    mid_hit[{2'(i), 2'(j)}][k] = CMP1_lmsk[{2'(k), 2'(i)}] & (CMP1_word[{2'(k), 2'(i)}][3:2] == 2'(j));
                end
            end
        end
    end : HITTER

    logic [1:0]  hit_src0 [0:15];
    logic [1:0]  hit_src1 [0:15];
    always_comb begin : HIT_SRC
        for (int i = 0; i < 16; i++) begin
            hit_src0[i]                = mid_hit [i][0] ? 2'd0 : mid_hit [i][1] ? 2'd1 : mid_hit [i][2] ? 2'd2 : 2'd3;
            hit_src1[{i[1:0], i[3:2]}] = word_hit[i][0] ? 2'd0 : word_hit[i][1] ? 2'd1 : word_hit[i][2] ? 2'd2 : 2'd3;
        end
    end : HIT_SRC

    logic [1:0]  SCAGA0_src0 [0:15];
    logic [1:0]  SCAGA0_src1 [0:15];
    logic [15:0] SCAGA0_we;
    always_ff @(posedge clk) begin : SCAGA0
        if (SCAGA0_take) begin
            for (int i = 0; i < 16; i++) begin
                SCAGA0_we  [i]                <= |word_hit[i] & ~CMP1_op[2];
                SCAGA0_src0[i]                <= hit_src0[i];
                SCAGA0_src1[i]                <= hit_src1[i];
            end
        end
        for (int i = 0; i < 16; i++) begin
            SCAGA_src0[i] <= DLY1_vld ? DLY1_src0[i] : SCAGA0_take ? hit_src0[i] : SCAGA0_src0[i];
            SCAGA_src1[i] <= DLY1_vld ? DLY1_src1[i] : SCAGA0_take ? hit_src1[i] : SCAGA0_src1[i];
        end
    end : SCAGA0

    //So scaga was the worst path, hence i just precomputed it early, as usual
    //nothing extraordinary
    logic  SCAGA0_vld, SCAGA0_take;
    assign SCAGA0_take = ~SCAGA0_vld | (SCAGA1_take & ~SCAGA0_wait);

    logic  SCAGA0_wait, scaga0_wait;
    assign scaga0_wait = DLY1_vld & (SCAGA0_take ? CMP1_vld & ~CMP1_op[2] : SCAGA0_vld & ~SCAGA0_tag[15]);
    always_ff @(posedge clk or negedge rst_n) begin : SCAGA0_RST
        if (!rst_n) begin
            SCAGA0_vld  <= 1'b0;
            SCAGA0_wait <= 1'b0;
        end else begin
            SCAGA0_wait <= scaga0_wait;
            if (SCAGA0_take) begin
                SCAGA0_vld <= CMP1_vld;
            end
        end
    end : SCAGA0_RST

    //CRRY everything else
    logic [15:0] SCAGA0_lmsk;
    logic [0:0]  SCAGA0_last;
    logic [17:0] SCAGA0_tag;
    logic [5:0]  SCAGA0_row;
    logic [3:0]  SCAGA0_addrlo [0:15];
    logic [33:0] SCAGA0_data   [0:15];
    logic [4:0]  SCAGA0_idx, SCAGA0_stidx, scaga0_stidx;
    logic [15:0][33:0] st_data;
    assign scaga0_stidx = scaga0_wait ? (SCAGA0_take ? CMP1_idx : SCAGA0_idx) : (CMP1_take ? CMP0_idx : CMP1_idx);
    assign st_data      = Q_Q_data[SCAGA0_stidx];
    always_ff @(posedge clk) begin : SCAGA0_CRRY
        SCAGA0_stidx <= scaga0_stidx;
        if (SCAGA0_take) begin
            SCAGA0_line <= CMP1_line;
            SCAGA0_lmsk <= CMP1_lmsk;
            SCAGA0_last <= CMP1_last;
            SCAGA0_idx  <= CMP1_idx;
            SCAGA0_row  <= CMP1_row;
            SCAGA0_tag  <= {CMP1_memsz, CMP1_op, CMP1_PACK, CMP1_rd, CMP1_slot};
            for (int i = 0; i < 16; i++) begin
                SCAGA0_addrlo[i] <= CMP1_addrlo[i];
            end
        end
    end : SCAGA0_CRRY

    //So even right when starting fusion i was thinking about stuff and i was
    //just realizing what would i need to do to achieve 300MHz, one of those
    //things were a separate stage just for signal to travel between flops.
    //And so here we are, separate stage just for a signal to travel. Its not
    //exactly that tho, what i do is i move mux with DC_data to be before
    //SCAGA0_flops, that requires one more DLY stage, buut it would give
    //signals almost a full cycle to travel which hey ill take it. Also
    //additional latency doesn't matter whatsoever rn bc I am still on the
    //track to fitting under REG+14 cycles hit mem access which is crucial.
    always_ff @(posedge clk) begin : SCAGA0_IN
        if (DLY1_vld | SCAGA0_wait | SCAGA0_take) begin
            for (int i = 0; i < 16; i++) begin
                SCAGA0_data[i] <= DLY1_vld ? (DLY1_isDC ? {2'b00, DC_out[i]} : ARNA_rdata[i]) : st_data[{i[1:0], i[3:2]}];
            end
        end
    end : SCAGA0_IN

    //=> SCAGA1 (Scatter or Gather 1) <=//
    //Yup spilling it in two, as usual, bc it doesn't fit and it was 11K luts
    //dude thats outregious, hopefully it helps
    //Can i complain a lil bit, vivado runs take so freaking long and take up
    //so much run, obv i run them in parallel and stuff but still, it kills
    //whole workflow man
    logic [33:0] SCAGA_mid  [0:15];
    logic [33:0] SCAGA_out  [0:15];
    logic [1:0]  SCAGA_src0 [0:15];
    logic [1:0]  SCAGA_src1 [0:15];
    always_comb begin : SCAGA
        for (int i = 0; i < 16; i++) begin
            SCAGA_mid[i] = SCAGA0_data[{i[3:2], SCAGA_src0[i]}];
        end
        for (int i = 0; i < 16; i++) begin
            SCAGA_out[i] = SCAGA_mid[{SCAGA_src1[i], i[1:0]}];
        end
    end : SCAGA

    always_ff @(posedge clk) begin : SCAGA1
        if (SCAGA1_take) begin
            COAL_we <= SCAGA0_we & ~bad_arna;
            for (int i = 0; i < 16; i++) begin
                COAL_data[i] <= SCAGA_out[{i[1:0], i[3:2]}];
            end
        end
    end : SCAGA1

    logic  SCAGA1_take, SCAGA1_done, SCAGA1_abort, SCAGA1_more;
    assign SCAGA1_take = SCAGA1_done | (SCAGA1_abort & DC_miss);

    logic  scaga1_vld, scaga1_far, scaga1_awck;
    assign scaga1_vld       = SCAGA1_take ? SCAGA0_vld & ~SCAGA0_wait       : COAL_vld;
    assign coal_scaga1_isDC = SCAGA1_take ? SCAGA0_vld & &SCAGA0_tag[15:13] : COAL_isDC;
    assign scaga1_far       = SCAGA1_take ? SCAGA0_tag[14]                  : COAL_op[1];
    assign scaga1_awck      = dc_scaga1_awck | (scaga1_vld & ~coal_scaga1_isDC & (~scaga1_far | UC_rdy));

    logic  COAL_isDC;
    always_ff @(posedge clk or negedge rst_n) begin : SCAGA1_RST
        if (!rst_n) begin
            COAL_vld     <= 1'b0;
            COAL_isDC    <= 1'b0;
            SCAGA1_done  <= 1'b1;
            SCAGA1_abort <= 1'b0;
            SCAGA1_more  <= 1'b0;
        end else begin
            COAL_vld     <= scaga1_vld;
            COAL_isDC    <= coal_scaga1_isDC;
            SCAGA1_done  <= ~scaga1_vld | (scaga1_awck & ~dc_scaga1_rply & scaga1_coalend);
            SCAGA1_abort <= scaga1_awck & ~dc_scaga1_rply & beat_more;
            SCAGA1_more  <= dc_scaga1_rply ? ~scaga1_rplyend : scaga1_awck & ~scaga1_coalend;
        end
    end : SCAGA1_RST

    //guard catches bad arna writes, like a heap accessing stack or
    //out-of-bounds access
    logic [15:0] bad_arna;
    always_comb begin : GUARD
        bad_arna = 16'h0;
        for (int i = 0; i < 16; i++) begin
            if (~SCAGA0_tag[14]) begin //wasting a goddamn LUT
                if (~SCAGA0_tag[13]) begin //stack
                    //For neighbor stack, loads can technically "segfault" but stores can't
                    //Neighbor stack is when one lane accesses other's lane
                    //data btw, its apparently useful for ddx so here it is
                    bad_arna[i] = (SCAGA0_line[25:4] != 22'h0) | (|SCAGA0_line[3:0] & ~SCAGA0_tag[15]) | ({1'b0, SCAGA0_addrlo[i]} >= ARNA_size);
                end else begin
                    bad_arna[i] = (SCAGA0_line[25:9] != 17'h0) | ({1'b0, ~SCAGA0_line[8:5]} < ARNA_size);
                end
            end
        end
    end : GUARD

    logic  [1:0] SCAGA1_memsz, beat_nxt;
    logic  [0:0] RPLY_end, COAL_end;
    assign beat_nxt = SCAGA1_beat + 2'h1;

    logic  scaga1_rplyend, scaga1_coalend;
    assign scaga1_rplyend = beat_more ? beat_nxt == SCAGA1_memsz : ~|RPLY[RPLY_slot][21:20];
    assign scaga1_coalend = beat_more ? beat_nxt == COAL_memsz   : SCAGA1_take ? ~|SCAGA0_tag[17:16] : ~|COAL_memsz;
    always_ff @(posedge clk) begin : SIZE_FF
        if (~beat_more) begin
            SCAGA1_memsz <= RPLY[RPLY_slot][21:20];
        end
        RPLY_end <= scaga1_rplyend;
        COAL_end <= scaga1_coalend;
    end : SIZE_FF

    //scaga beat counts up if there are more incoming beast, otherwise resets
    //to zero, so that COAL knows when to hold onto same row
    logic beat_end;
    logic beat_last; //don't feel like [0:0]
    always_comb begin : X4
        beat_end  = SCAGA1_rply ? RPLY_end : COAL_end;
        beat_last = ~SCAGA1_more | (DC_miss & |SCAGA1_beat);
        beat_more = ~beat_last;
    end : X4

    always_ff @(posedge clk or negedge rst_n) begin : X4_FF
        if (!rst_n) begin
            SCAGA1_beat <= 2'h0;
        end else begin
            SCAGA1_beat <= beat_more ? SCAGA1_beat + 2'h1 : 2'h0;
        end
    end : X4_FF

    logic [5:0] COAL_row;
    logic [15:0] SCAGA1_bad;
    always_ff @(posedge clk) begin : SCAGA1_CRRY
        if (SCAGA1_take) begin
            cyc_line  <= SCAGA0_line;
            SCAGA1_bad <= bad_arna;
            COAL_lmsk <= SCAGA0_lmsk;
            COAL_last <= SCAGA0_last;
            COAL_row  <= SCAGA0_row;
            {COAL_memsz, COAL_op, COAL_PACK, COAL_rd, COAL_slot} <= SCAGA0_tag;
            for (int i = 0; i < 16; i++) begin
                COAL_addrlo[i] <= SCAGA0_addrlo[i];
            end
        end
    end : SCAGA1_CRRY

    logic  scaga1_anybad;
    assign scaga1_anybad = COAL_vld & |(SCAGA1_bad & COAL_lmsk); //ignore msked as usual
    assign bad_stack     = scaga1_anybad & ~COAL_op[0];
    assign bad_heap      = scaga1_anybad &  COAL_op[0];

    //=> DLY0 (Delay 0) <=//
    //So essentially two DLY stages that delay all those signals for the SAM.
    //I need to do it to 1) so SAM can identify which request is it, 2) to
    //accept altered data like lmsk and last. If you are wondering why am
    //i carrying rd too, bc couple of ffs are better than 64:1 read mux or
    //a copy of lutram.
    logic [0:0] DLY0_vld;
    always_ff @(posedge clk or negedge rst_n) begin : DLY0_RST
        if (!rst_n) begin
            DLY0_vld <= 1'b0;
        end else begin
            DLY0_vld <= (SCAGA1_rply | DC_awck | (ARNA_awck & COAL_op[2])) & ~(DC_miss & |SCAGA1_beat);
        end
    end : DLY0_RST

    logic [15:0] DLY0_lmsk, DLY0_bad;
    logic [21:0] DLY0_tag;
    logic [15:0][3:0] DLY0_src;
    logic [0:0]  DLY0_isDC, DLY0_end;
    always_ff @(posedge clk) begin : DLY0_CRRY
        //RPLY_vld is one when replayed value gets into DC read again. And
        //when it does it, we move it back to here
        DLY0_lmsk <= SCAGA1_rply ? RPLY[SCAGA1_slot][101:86] : COAL_lmsk;
        DLY0_bad  <= {16{~SCAGA1_rply}} & SCAGA1_bad;
        DLY0_tag  <= (SCAGA1_rply ? RPLY[SCAGA1_slot][21:0] : {COAL_memsz, COAL_row, COAL_last, COAL_PACK, COAL_rd, COAL_slot}) | {18'h0, SCAGA1_beat, 2'h0};
        for (int i = 0; i < 16; i++) begin
            //xoring(at the end) works for neighboring stack but does nothing
            //to regular accesses bc line is always_ 0 for arna stack
            DLY0_src[i] <= SCAGA1_rply ? RPLY[SCAGA1_slot][4*i + 22 +: 4] | {2'h0, SCAGA1_beat} : COAL_op[0] ? COAL_addrlo[i] | {2'h0, SCAGA1_beat} : 4'(i) ^ cyc_line[3:0];
        end
        DLY0_isDC <= SCAGA1_rply | DC_awck;
        DLY0_end  <= beat_end;
    end : DLY0_CRRY

    //=> DLY1 (Delay 1) / RPLY (Replay)<=//
    //I reallylike word DLY actuall, honestly if you didn't noticed i love
    //acronyms and shortening words. I don't know why, maybe bc i consider
    //them unefficient, like Claude Shannon said, english is 25% efficient or
    //something.
    //Double stage, not a huge fan of it, althought honestly i am a huge fan
    //of it lmao. Essentially on a DC's miss COAL has to store all this bs
    //about missed req like a lmsk and blah blah, that will go into lutram.
    //And after req arrives and gets replayed by a DC COAL can send it back
    //safe and sound.
    logic [0:0] DLY1_vld;
    always_ff @(posedge clk or negedge rst_n) begin : DLY1_RST
        if (!rst_n) begin
            DLY1_vld <= 1'b0;
        end else begin
            DLY1_vld <= DLY0_vld & ~DC_miss;
        end
    end : DLY1_RST

    logic [1:0] ga_src0 [0:15];
    always_comb begin : GA_PICK
        for (int i = 0; i < 4; i++) begin
            for (int j = 0; j < 4; j++) begin
                ga_src0[{2'(i), 2'(j)}] = 2'b00;
                for (int k = 0; k < 4; k++) begin
                    ga_src0[{2'(i), 2'(j)}] = ga_src0[{2'(i), 2'(j)}]
                                            | (DLY0_src[{2'(k), 2'(j)}][1:0] & {2{DLY0_lmsk[{2'(k), 2'(j)}] & (DLY0_src[{2'(k), 2'(j)}][3:2] == 2'(i))}});
                end
            end
        end
    end : GA_PICK

    logic [15:0] DLY1_lmsk, DLY1_bad;
    logic [19:0] DLY1_tag;
    logic [0:0]  DLY1_isDC;
    logic [1:0]  DLY1_src0 [0:15];
    logic [1:0]  DLY1_src1 [0:15];
    always_ff @(posedge clk) begin : DLY1_CRRY
        DLY1_lmsk <= DLY0_lmsk;
        DLY1_bad  <= DLY0_bad;
        DLY1_tag  <= {DLY0_tag[19:14], DLY0_tag[13] & DLY0_end, DLY0_tag[12:0]};
        DLY1_isDC <= DLY0_isDC;
        for (int i = 0; i < 16; i++) begin
            DLY1_src0[i] <= ga_src0[i];
            DLY1_src1[i] <= DLY0_src[i][3:2];
        end
    end : DLY1_CRRY

    (* ram_style = "distributed" *) logic [101:0] RPLY [0:31];
    always_ff @(posedge clk) begin
        if (DC_miss) begin
            //DC_ms is either req_id or RD_slot on a double miss
            //Whole src
            RPLY[DC_ms] <= {DLY0_lmsk, DLY0_src, DLY0_tag};
        end
    end

    //=> DLY2 (Delay 2) <=//
    logic [0:0] DLY2_vld;
    always_ff @(posedge clk or negedge rst_n) begin : DLY2_RST
        if (!rst_n) begin
            DLY2_vld <= 1'b0;
        end else begin
            DLY2_vld <= DLY1_vld;
        end
    end : DLY2_RST

    logic [15:0] DLY2_lmsk, DLY2_bad;
    logic [19:0] DLY2_tag;
    always_ff @(posedge clk) begin : DLY2_CRRY
        DLY2_lmsk <= DLY1_lmsk;
        DLY2_bad  <= DLY1_bad;
        DLY2_tag  <= DLY1_tag;
    end : DLY2_CRRY

    assign DLY2_PACK = DLY2_tag[12:8];
    assign DLY2_slot = DLY2_tag[1:0];

    //=> GA (Gather) <=//
    //Tribute to my CPU
    always_ff @(posedge clk or negedge rst_n) begin : GA_RST
        if (!rst_n) begin
            GA_vld <= 1'b0;
        end else begin
            GA_vld <= DLY2_vld;
        end
    end : GA_RST

    always_ff @(posedge clk) begin : GA_CRRY
        GA_lmsk <= DLY2_lmsk;
        {GA_row, GA_last, GA_PACK, GA_rd, GA_slot} <= DLY2_tag;
        for (int i = 0; i < 16; i++) begin
            GA_data[i] <= SCAGA_out[i] | {{2{DLY2_bad[i]}}, 32'h0};
        end
    end : GA_CRRY
endmodule
