`include "ledger_codes.vh"

// 班结账本（能量归属 + 票据计数）。班结只拍快照和划界，从不动会话、费率或
// 凭证；开放会话在班结后继续按原口径计量。班界两侧读数齐备并取得有效边界
// 证明前，跨界增量整笔挂在未归属账上；补证只调整前后两班的能量归属，不重算
// 任何已签出凭证。
//
// 口径边界：金额与待交金额的权威账在 berth_accounts 与不可变凭证里，本模块
// 不复制 48 位金额、不做乘法，只保留能量（用量）归属与窄票据计数。未归属
// 金额可由边界视图的费率与未归属能量独立复核。最近两班用固定命名寄存器，
// 四泊位挂账显式展开，无动态索引数组。
module shift_ledger (
    input wire clk,
    input wire rst,
    input wire [1:0] bay,
    input wire close_shift,
    input wire prove,
    input wire [23:0] prove_count,
    input wire sample_billed,
    input wire [23:0] sample_units_in,
    input wire open_session,
    input wire posted,
    input wire handoff,
    input wire [15:0] live_session,
    input wire [23:0] live_meter,
    input wire [1:0] read_page,
    input wire [15:0] read_shift,
    input wire [2:0] global_pending_count,
    input wire snap_active0, input wire snap_active1,
    input wire snap_active2, input wire snap_active3,
    input wire snap_seeded0, input wire snap_seeded1,
    input wire snap_seeded2, input wire snap_seeded3,
    input wire [7:0] snap_session0, input wire [7:0] snap_session1,
    input wire [7:0] snap_session2, input wire [7:0] snap_session3,
    input wire [23:0] snap_count0, input wire [23:0] snap_count1,
    input wire [23:0] snap_count2, input wire [23:0] snap_count3,
    input wire [23:0] snap_units0, input wire [23:0] snap_units1,
    input wire [23:0] snap_units2, input wire [23:0] snap_units3,
    output reg [4:0] close_status,
    output reg [4:0] prove_status,
    output reg [159:0] close_view,
    output reg [159:0] read_view,
    output reg [159:0] boundary_view,
    output reg [15:0] current_shift,
    output reg [23:0] unassigned_units
);
    localparam [15:0] SHIFT_LIMIT = 16'hffff;

    // A 当前班（较新），B 前一班（较旧），固定命名。
    reg [15:0] a_id, b_id;
    reg a_valid, b_valid;
    reg [23:0] a_units, b_units;
    reg [7:0] a_signed_n, b_signed_n;         // 班内签出票据张数（饱和）
    reg [7:0] a_delivered_n, b_delivered_n;   // 班内柜台接收张数（饱和）
    reg [2:0] a_pending_n, b_pending_n;      // 班结时点已签未交张数
    reg [15:0] a_adj_out, b_adj_out;         // 补证划出本班能量（饱和）
    reg global_limited;
    // 当前开放班的票据累计；班结时封存进班记录后清零。
    reg [7:0] cur_signed_n;
    reg [7:0] cur_delivered_n;
    // 首次班结之前的票据累计（尚无可归属班次），首次班结带入班 1。
    reg [7:0] pre_signed_n;
    reg [7:0] pre_delivered_n;

    // 四泊位跨界挂账。ring=0 界前班在 B，=1 在 A（正常班结落在 B）。
    reg [3:0] slot_open;
    reg [3:0] slot_resolved;
    reg [3:0] base_live;                     // 该泊位基线对当前会话有效
    reg [7:0] s_session [0:3];
    reg [23:0] s_bound [0:3];
    reg [19:0] s_base [0:3];                 // 上班结时点会话累计基线（饱和）
    reg [19:0] s_punits [0:3];   // 跨界首读增量（受 max_step 约束，饱和）
    reg [3:0] s_ring;

    function [23:0] sat24;
        input [24:0] v;
        sat24 = v[24] ? 24'hffffff : v[23:0];
    endfunction
    function [7:0] sat8;
        input [8:0] v;
        sat8 = v[8] ? 8'hff : v[7:0];
    endfunction

    wire s_open = slot_open[bay];
    wire s_resolved = slot_resolved[bay];
    wire [7:0] s_session_b = s_session[bay];
    wire [23:0] s_bound_b = s_bound[bay];
    wire [19:0] s_punits_b = s_punits[bay];
    wire s_ring_b = s_ring[bay];

    // 班界后首个产生实增量的读数：整笔挂未归属。建锚采样增量为 0，
    // 不构成用量，自然被 sample_units_in != 0 排除。
    wire boundary_hit = sample_billed && (sample_units_in != 0) &&
                        s_open && !s_resolved;
    wire [23:0] first_delta = sample_units_in;
    wire [24:0] park_units_next = {1'b0, unassigned_units} +
                                  {1'b0, first_delta};

    // 补证：边界读数须落在 [界值, 跨界首读] 的模区间内。拆分只针对已挂未归属
    // 的首读增量 parked，不触及之后已正常计入本班的班内读数。
    wire [23:0] proof_before = prove_count - s_bound_b;
    wire proof_order_ok = proof_before <= {4'b0, s_punits_b};
    wire [23:0] proof_after = {4'b0, s_punits_b} - proof_before;
    wire prior_live = s_ring_b ? a_valid : b_valid;

    always @* begin
        close_status = current_shift == SHIFT_LIMIT ? `ST_EXHAUSTED : `ST_OK;
        if (!s_open) begin
            prove_status = `ST_NO_SESSION;
        end else if (live_session[7:0] != s_session_b) begin
            prove_status = `ST_ID;
        end else if (!s_resolved) begin
            prove_status = `ST_PHASE;
        end else if (!proof_order_ok) begin
            prove_status = `ST_STALE;
        end else if (!prior_live || !a_valid) begin
            prove_status = `ST_EVENT;
        end else begin
            prove_status = `ST_OK;
        end
    end

    // 班结能量口径：全站班内确认 = Σ活跃累计 − Σ有效基线 − Σ有效挂账。
    // 会话匹配比较器只生成一次，供口径选择与立界保留判断共享。
    wire match0 = s_session[0] == snap_session0;
    wire match1 = s_session[1] == snap_session1;
    wire match2 = s_session[2] == snap_session2;
    wire match3 = s_session[3] == snap_session3;
    wire live0 = snap_active0 && base_live[0] && match0;
    wire live1 = snap_active1 && base_live[1] && match1;
    wire live2 = snap_active2 && base_live[2] && match2;
    wire live3 = snap_active3 && base_live[3] && match3;
    wire [25:0] sum_units =
        {2'b0, snap_active0 ? snap_units0 : 24'b0} +
        {2'b0, snap_active1 ? snap_units1 : 24'b0} +
        {2'b0, snap_active2 ? snap_units2 : 24'b0} +
        {2'b0, snap_active3 ? snap_units3 : 24'b0};
    wire [25:0] sum_base =
        {6'b0, live0 ? s_base[0] : 20'b0} +
        {6'b0, live1 ? s_base[1] : 20'b0} +
        {6'b0, live2 ? s_base[2] : 20'b0} +
        {6'b0, live3 ? s_base[3] : 20'b0};
    wire [25:0] sum_park =
        {6'b0, live0 ? s_punits[0] : 20'b0} +
        {6'b0, live1 ? s_punits[1] : 20'b0} +
        {6'b0, live2 ? s_punits[2] : 20'b0} +
        {6'b0, live3 ? s_punits[3] : 20'b0};
    wire [23:0] close_units = (sum_units - sum_base - sum_park);

    always @* begin
        close_view = 0;
        close_view[15:0] = current_shift + (close_status == `ST_OK ? 1'b1 : 1'b0);
        close_view[31:16] = current_shift;
        close_view[63:32] = close_units;
        close_view[95:64] = unassigned_units;
        close_view[99:96] = global_pending_count;
        close_view[112] = sum_units[25];
    end

    // 历史班结查询。bit16 为命中标志；数据字段从 bit17 起，避免与标志重叠。
    // 班号在两槽中按值匹配，不依赖奇偶（班结会令记录在 A/B 间迁移）。
    wire hit_a = a_valid && a_id == read_shift;
    wire hit_b = b_valid && b_id == read_shift;
    wire read_sel = hit_a;                       // 命中 A 取 A，否则取 B
    wire read_hit = hit_a || hit_b;
    always @* begin
        read_view = 0;
        if (!read_hit) begin
            read_view[15:0] = read_shift;
        end else begin
            read_view[15:0] = read_sel ? a_id : b_id;
            read_view[16] = 1'b1;
            read_view[147] = global_limited;
            case (read_page)
                2'd1: begin
                    read_view[32:17] = read_sel ? a_signed_n : b_signed_n;
                    read_view[48:33] = read_sel ? a_delivered_n : b_delivered_n;
                    read_view[52:49] = read_sel ? a_pending_n : b_pending_n;
                end
                default: begin
                    // 页 0 与默认页：班内确认用量 + 补证划出量。
                    read_view[40:17] = read_sel ? a_units : b_units;
                    read_view[64:41] = read_sel ? a_adj_out : b_adj_out;
                end
            endcase
        end
    end

    always @* begin
        boundary_view = 0;
        boundary_view[7:0] = s_session_b;
        boundary_view[55:32] = s_bound_b;
        boundary_view[83:64] = s_punits_b;
        boundary_view[144] = s_open;
        boundary_view[145] = s_resolved;
    end

    wire [24:0] prior_units_next = s_ring_b ?
                {1'b0, a_units} + {1'b0, proof_before} :
                {1'b0, b_units} + {1'b0, proof_before};
    wire [16:0] prior_out_next = s_ring_b ?
                {1'b0, a_adj_out} + {1'b0, proof_before[15:0]} :
                {1'b0, b_adj_out} + {1'b0, proof_before[15:0]};
    wire [24:0] a_units_proof = {1'b0, a_units} + {1'b0, proof_after};

    integer i;
    always @(posedge clk) begin
        if (rst) begin
            current_shift <= 0;
            unassigned_units <= 0;
            global_limited <= 1'b0;
            a_valid <= 1'b0; b_valid <= 1'b0;
            a_id<=0; b_id<=0; a_units<=0; b_units<=0;
            a_signed_n<=0; b_signed_n<=0; a_delivered_n<=0; b_delivered_n<=0;
            a_pending_n<=0; b_pending_n<=0;
            a_adj_out<=0; b_adj_out<=0;
            pre_signed_n<=0; pre_delivered_n<=0;
            cur_signed_n<=0; cur_delivered_n<=0;
            slot_open <= 0; slot_resolved <= 0; s_ring <= 0;
            base_live <= 0;
            for (i = 0; i < 4; i = i + 1) begin
                s_session[i] <= 0;
                s_bound[i] <= 0;
                s_base[i] <= 0;
                s_punits[i] <= 0;
            end
        end else begin
            // 班结：A 旧值退到 B，新班写 A；活跃有锚会话立界指向 B。
            if (close_shift && close_status == `ST_OK) begin
                current_shift <= current_shift + 1'b1;
                b_valid <= a_valid;
                b_id <= a_id; b_units <= a_units;
                b_signed_n <= a_signed_n; b_delivered_n <= a_delivered_n;
                b_pending_n <= a_pending_n;
                b_adj_out <= a_adj_out;

                a_valid <= 1'b1;
                a_id <= current_shift + 1'b1;
                a_units <= close_units;
                // 封存本班票据计数：首次班结并入班结前累计，之后取当前班累计。
                a_signed_n <= a_valid ? cur_signed_n : pre_signed_n;
                a_delivered_n <= a_valid ? cur_delivered_n : pre_delivered_n;
                a_pending_n <= global_pending_count;
                a_adj_out <= 0;
                cur_signed_n <= 0;
                cur_delivered_n <= 0;

                // A 旧记录退到 B：所有指向 A 的保留挂账槽改为指向 B。
                if (a_valid) begin
                    for (i = 0; i < 4; i = i + 1) begin
                        if (slot_open[i] && s_ring[i])
                            s_ring[i] <= 1'b0;
                    end
                end

                // 已存在同会话的挂账槽时保留（含待补证状态），仅对新活跃会话立界。
                // s_base 由下方统一刷新，这里不重复写。
                if (snap_active0 && snap_seeded0 &&
                    !(slot_open[0] && match0)) begin
                    slot_open[0]<=1'b1; slot_resolved[0]<=1'b0;
                    s_session[0]<=snap_session0;
                    s_bound[0]<=snap_count0;
                    s_punits[0]<=0; s_ring[0]<=~a_valid;
                end
                if (snap_active1 && snap_seeded1 &&
                    !(slot_open[1] && match1)) begin
                    slot_open[1]<=1'b1; slot_resolved[1]<=1'b0;
                    s_session[1]<=snap_session1;
                    s_bound[1]<=snap_count1;
                    s_punits[1]<=0; s_ring[1]<=~a_valid;
                end
                if (snap_active2 && snap_seeded2 &&
                    !(slot_open[2] && match2)) begin
                    slot_open[2]<=1'b1; slot_resolved[2]<=1'b0;
                    s_session[2]<=snap_session2;
                    s_bound[2]<=snap_count2;
                    s_punits[2]<=0; s_ring[2]<=~a_valid;
                end
                if (snap_active3 && snap_seeded3 &&
                    !(slot_open[3] && match3)) begin
                    slot_open[3]<=1'b1; slot_resolved[3]<=1'b0;
                    s_session[3]<=snap_session3;
                    s_bound[3]<=snap_count3;
                    s_punits[3]<=0; s_ring[3]<=~a_valid;
                end

                // 刷新各活跃泊位的班界基线到当前累计，作为下一上班结口径。
                if (snap_active0) begin base_live[0] <= 1'b1; s_base[0] <= snap_units0[19:0]; end
                if (snap_active1) begin base_live[1] <= 1'b1; s_base[1] <= snap_units1[19:0]; end
                if (snap_active2) begin base_live[2] <= 1'b1; s_base[2] <= snap_units2[19:0]; end
                if (snap_active3) begin base_live[3] <= 1'b1; s_base[3] <= snap_units3[19:0]; end
            end

            // 班界后首个有效读数：整笔能量挂未归属。
            if (boundary_hit) begin
                slot_resolved[bay] <= 1'b1;
                s_punits[bay] <= first_delta[19:0];
                unassigned_units <= sat24(park_units_next);
                if (park_units_next[32])
                    global_limited <= 1'b1;
            end

            if (open_session) begin
                slot_open[bay] <= 1'b0;
                slot_resolved[bay] <= 1'b0;
                base_live[bay] <= 1'b0;
                s_base[bay] <= 0;
                s_punits[bay] <= 0;
            end

            // 签出凭证整张归当前班，票只计一次；清本泊位挂账。
            if (posted) begin
                if (a_valid)
                    cur_signed_n <= sat8({1'b0, cur_signed_n} + 9'd1);
                else
                    pre_signed_n <= sat8({1'b0, pre_signed_n} + 9'd1);
                slot_open[bay] <= 1'b0;
                slot_resolved[bay] <= 1'b0;
            end

            if (handoff) begin
                if (a_valid)
                    cur_delivered_n <= sat8({1'b0, cur_delivered_n} + 9'd1);
                else
                    pre_delivered_n <= sat8({1'b0, pre_delivered_n} + 9'd1);
            end

            // 补证：界前槽加 before，A 槽加 after，未归属整笔转出（纯能量）。
            if (prove && prove_status == `ST_OK) begin
                if (s_ring_b) begin
                    a_units <= sat24(prior_units_next);
                    a_adj_out <= prior_out_next[16] ? 16'hffff : prior_out_next[15:0];
                end else begin
                    b_units <= sat24(prior_units_next);
                    b_adj_out <= prior_out_next[16] ? 16'hffff : prior_out_next[15:0];
                    a_units <= sat24(a_units_proof);
                end
                unassigned_units <= unassigned_units - {4'b0, s_punits_b};
                // 补证后挂账全部分摊进前后班记录，清空 parked；base 维持班结封存点。
                s_punits[bay] <= 0;
                slot_open[bay] <= 1'b0;
                slot_resolved[bay] <= 1'b0;
            end
        end
    end
endmodule
