`timescale 1ns/1ps
`include "ledger_codes.vh"

// 班结验收台架：
//  - 在含开放会话、已签未交账单、跨界缺读的时点做班结；
//  - 后一班观测跨界首读、补证、同一笔出口接收；
//  - 两个班次 + 明确标出的未归属，与实际累计用量和票据张数对齐；
//  - 班结与调整不重复计算已签出的票。
module shift_tb;
    `include "harness.svh"

    // OP_SHIFT 子码放在 data[31:24]。
    function [63:0] shift_close_payload;
        input [15:0] expected;
        // [31:24]=1，[15:0]=预期当前班号。
        shift_close_payload = {32'b0, 8'd1, 8'b0, expected};
    endfunction
    function [63:0] shift_read_payload;
        input [1:0] page;
        input [15:0] id;
        // [31:24]=2，[16]=页，[15:0]=班号。
        shift_read_payload = {32'b0, 8'd2, 7'b0, page[0], id};
    endfunction
    function [63:0] shift_proof_payload;
        input [15:0] expected;
        input [23:0] boundary_count;
        // [63:48]=界前班号，[31:24]=3，[23:0]=边界表值。
        shift_proof_payload = {expected, 16'b0, 8'd3, boundary_count};
    endfunction
    function [63:0] shift_slot_payload;
        // [31:24]=4。
        shift_slot_payload = {32'b0, 8'd4, 24'b0};
    endfunction

    task shift_close;
        input [15:0] expected;
        input [4:0] status;
        begin
            transact(`OP_SHIFT, 0, 0, shift_close_payload(expected), status);
        end
    endtask
    task shift_read;
        input [1:0] page;
        input [15:0] id;
        input [4:0] status;
        begin
            transact(`OP_SHIFT, 0, 0, shift_read_payload(page, id), status);
        end
    endtask
    task shift_proof;
        input [1:0] bay;
        input [15:0] expected;
        input [23:0] boundary_count;
        input [4:0] status;
        begin
            transact(`OP_SHIFT, bay, 0, shift_proof_payload(expected, boundary_count), status);
        end
    endtask
    task shift_slot;
        input [1:0] bay;
        begin
            transact(`OP_SHIFT, bay, 0, shift_slot_payload(), `ST_OK);
        end
    endtask

    task ship_invoice;
        input [159:0] expected;
        begin
            @(negedge clk);
            expect_eq(invoice_valid, 1, "dispatcher has an invoice");
            expect_eq(invoice_data, expected, "exact invoice at output");
            invoice_ready = 1;
            @(posedge clk);
            #1;
            expect_eq(last_invoice, expected, "receiver accepted exact invoice");
            @(negedge clk);
            invoice_ready = 0;
        end
    endtask

    reg [159:0] inv_a;
    reg [159:0] inv_b;
    reg [31:0] cap_s1;
    reg [31:0] cap_s2;
    reg [31:0] cap_unassigned;

    initial begin
        reset_bus();
        // 费率：泊位 0 单价 10，泊位 1 单价 3。
        add_rate(0, 0, 10);
        add_rate(1, 0, 3);

        // 两个泊位开放会话（仪表 10 / 20），各自建立锚并产生班内用量。
        open_bay(0, 1, 0, 10, 24'h100000);
        sample(0, 1, 10, 0, 24'd100, `ST_OK);          // 仅锚
        sample(0, 1, 10, 1, 24'd140, `ST_OK);          // +40 班内确认
        open_bay(1, 2, 1, 20, 24'h100000);
        sample(1, 2, 20, 0, 24'd50, `ST_OK);           // 仅锚
        sample(1, 2, 20, 1, 24'd56, `ST_OK);           // +6 班内确认

        // 泊位 1 先签出一张票但不交到柜台（已签未交，金额 6*3=18）。
        transact(`OP_FINISH, 1, 2, 0, `ST_OK);
        inv_a = result;
        check_invoice(inv_a, 1, 2, 1, 3, 6, 18, 0);
        expect_eq(invoice_valid, 1, "ticket queued, not yet handed over");

        // ---- 班结 1：开放会话(泊位0) + 已签未交(泊位1票) + 泊位0跨界缺读 ----
        shift_close(0, `ST_OK);
        expect_eq(result[15:0], 1, "first shift number issued");
        expect_eq(result[31:16], 0, "response carries prior shift number");
        expect_eq(result[63:32], 40, "shift 1 confirmed energy from open session");
        expect_eq(result[99:96], 1, "one signed-not-delivered ticket at close");
        expect_eq(result[95:64], 0, "nothing unassigned before cross-boundary read");

        // 班结可查询：页 0 用量，页 1 票据计数，默认页同用量口径。
        shift_read(0, 1, `ST_OK);
        expect_eq(result[16], 1, "historical shift found");
        expect_eq(result[40:17], 40, "stored shift 1 energy");
        shift_read(1, 1, `ST_OK);
        expect_eq(result[32:17], 1, "shift 1 signed ticket count");
        expect_eq(result[48:33], 0, "shift 1 delivered count zero at close");
        expect_eq(result[52:49], 1, "shift 1 pending ticket count snapshot");
        // 不存在的班号返回未命中。
        shift_read(0, 7, `ST_EVENT);
        expect_eq(result[16], 0, "missing shift marked absent");

        // 原会话继续办理：班界后首个有效读数 +30，整笔进未归属。
        sample(0, 1, 10, 2, 24'd170, `ST_OK);
        shift_slot(0);
        expect_eq(result[144], 1, "boundary slot open for berth 0");
        expect_eq(result[145], 1, "boundary slot now resolved by first read");
        expect_eq(result[55:32], 140, "boundary anchor count retained");
        expect_eq(result[83:64], 30, "cross-boundary delta parked in slot");

        // 后续班内读数 +10 归当前班（班 2），不进未归属。
        sample(0, 1, 10, 3, 24'd180, `ST_OK);
        shift_close(0, `ST_EPOCH);                       // 预期班号错误被拒
        expect_eq(result[15:0], 1, "epoch conflict reports current shift");
        shift_read(0, 2, `ST_EVENT);                     // 班结未发生，班 2 不存在

        // 班 2 期间把上班签出的票交到柜台（同一笔出口接收）。
        ship_invoice(inv_a);
        transact(`OP_ACCOUNT, 1, 0, 1, `ST_OK);
        expect_eq(result[63:0], 0, "berth 1 pending amount retired");
        expect_eq(result[127:64], 18, "delivered amount restored from original ticket");

        // ---- 班结 2 ----
        shift_close(1, `ST_OK);
        expect_eq(result[15:0], 2, "second shift number issued");
        expect_eq(result[63:32], 10, "shift 2 confirmed energy excludes parked 30");
        expect_eq(result[95:64], 30, "unassigned energy still explicitly held");
        expect_eq(result[99:96], 0, "no new pending tickets at second close");
        cap_unassigned = result[95:64];

        // 总量对账：班 1 + 班 2 + 明确标出的未归属 = 泊位 0 实际累计 80，
        // 两班与未归属严格对齐仪表累计，无遗漏无重复。
        shift_read(0, 1, `ST_OK);
        cap_s1 = result[40:17];
        expect_eq(cap_s1, 40, "shift 1 energy for reconciliation");
        shift_read(0, 2, `ST_OK);
        cap_s2 = result[40:17];
        expect_eq(cap_s2, 10, "shift 2 energy for reconciliation");
        expect_eq(cap_s1 + cap_s2 + cap_unassigned, 80,
                  "two shifts plus unassigned match actual cumulative usage");

        // 班 2 票据页：柜台接收计入班 2，签出计数为 0（票在班 1 签的）。
        shift_read(1, 2, `ST_OK);
        expect_eq(result[32:17], 0, "shift 2 signed zero tickets (no double count)");
        expect_eq(result[48:33], 1, "shift 2 received the handed ticket");
        // 班 1 票据页保持签出 1、接收 0（票不属于班 2 的签出）。
        shift_read(1, 1, `ST_OK);
        expect_eq(result[32:17], 1, "shift 1 keeps its signed ticket");
        expect_eq(result[48:33], 0, "shift 1 delivery count unchanged");

        // ---- 后一班取得有效边界证明：170 中界前 12、界后 18 ----
        shift_proof(0, 1, 24'd152, `ST_OK);
        shift_slot(0);
        expect_eq(result[144], 0, "boundary slot closed after proof");

        // 班 1 调入 12（用量 40->52），班 2 调入 18（用量 10->28），未归属清零。
        shift_read(0, 1, `ST_OK);
        expect_eq(result[40:17], 52, "prior shift credited boundary-before energy");
        expect_eq(result[64:41], 12, "prior shift adjustment-out recorded");
        shift_read(0, 2, `ST_OK);
        expect_eq(result[40:17], 28, "current shift credited boundary-after energy");

        // 未归属口径查询：再做一次班结让应答带出全局未归属（应为 0）。
        sample(0, 1, 10, 4, 24'd185, `ST_OK);           // +5 班 3 班内
        shift_close(2, `ST_OK);
        expect_eq(result[95:64], 0, "unassigned fully reassigned after proof");
        expect_eq(result[63:32], 5, "shift 3 confirmed energy");

        // 关闭原会话（票正常签出）。会话 1 总用量 85（40+30+10+5），单价 10。
        transact(`OP_FINISH, 0, 1, 0, `ST_OK);
        inv_b = result;
        check_invoice(inv_b, 0, 1, 1, 10, 85, 850, 0);
        open_bay(0, 3, 0, 10, 24'h100000);
        sample(0, 3, 10, 0, 24'd200, `ST_OK);
        shift_close(3, `ST_OK);
        sample(0, 3, 10, 1, 24'd210, `ST_OK);           // +10 挂未归属
        shift_proof(0, 4, 24'd199, `ST_STALE);          // 早于界值 200
        shift_proof(0, 4, 24'd205, `ST_OK);             // 有效拆分
        shift_close(4, `ST_OK);
        expect_eq(result[95:64], 0, "second proof also clears unassigned");

        // 账户侧总量复核：泊位 0 历次会话最终以凭证为准，这里核对当前账户不丢量。
        transact(`OP_CHARGE, 0, 0, 0, `ST_OK);
        expect_eq(result[31:0], 10, "live charge reflects only current open session");

        $display("PASS shift: open/pending/cross-boundary close, proof reattribution, "
                 , "no ticket double-count, two shifts plus unassigned reconcile");
        $display("PASS shift: %0d assertions", assertions);
        $finish;
    end
endmodule
